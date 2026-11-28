"""Recording and replaying the creation time a write stored.

The managed ``created_at`` role is written once: a value that already carries a
creation time keeps it, so a second write of the same model value carries it back
instead of taking the clock again. Go records the stored value by writing it into
the model struct and TypeScript by writing it into the caller's object. A Python
model is frequently a frozen dataclass, which the runtime must never mutate, so
Python keeps the record here instead — keyed by the model value the write was
given, held weakly so an entry disappears with the value it describes — and writes
the value into the model only when the model accepts it.

Everything language-neutral about this rule lives in
``contract-tests/serialization/lifecycle-timestamps.yml``; this module is the
Python side of it.
"""

from __future__ import annotations

import weakref
from collections.abc import Callable, Mapping
from typing import Any

from .model import AttributeDefinition


class WriteClock:
    """One write's clock: the first read is taken, every later read repeats it.

    The creating write stamps ``created_at`` and ``updated_at`` from the same
    instant, so a write that consults the clock has to consult it once.
    """

    __slots__ = ("_read", "_value")

    def __init__(self, read_clock: Callable[[], str]) -> None:
        self._read = read_clock
        self._value: str | None = None

    def __call__(self) -> str:
        if self._value is None:
            self._value = self._read()
        return self._value


class CreatedAtLedger:
    """Remembers the creation time this table stored for a model value.

    A ledger is per table and shared with the handles derived from it, so a value
    written through ``with_lambda_timeout`` keeps its creation time when it is
    written again through the table it came from, and the other way round.

    Entries are held weakly: a model value that is no longer referenced drops its
    entry with it, so a long-lived table does not accumulate state for values the
    application has finished with. A model value that cannot be weakly referenced,
    or that is unhashable, is not tracked; the value is stamped by the clock on
    every write, exactly as before this ledger existed.
    """

    def __init__(self) -> None:
        self._entries: weakref.WeakKeyDictionary[Any, str] = weakref.WeakKeyDictionary()

    def creation_time(self, item: Any, clock: Callable[[], str]) -> str:
        """The creation time to store for an ``item`` that carries none.

        The value this table already stored for the same model value wins over the
        clock, which is what makes a repeated write of one value keep its creation
        time.
        """
        remembered = self._remembered(item)
        return remembered if remembered is not None else clock()

    def record(self, item: Any, created_at: str) -> None:
        """Remember ``created_at`` as the creation time this table stored for ``item``."""
        try:
            self._entries[item] = created_at
        except TypeError:
            return

    def _remembered(self, item: Any) -> str | None:
        try:
            return self._entries.get(item)
        except TypeError:
            return None


def record_created_at(
    ledger: CreatedAtLedger,
    item: Any,
    attribute: AttributeDefinition,
    dynamodb_item: Mapping[str, Any],
) -> None:
    """Record the creation time a write stored for ``item``.

    Go writes the stored value back into the model struct and TypeScript into the
    caller's object, so a second write of the same model value carries the creation
    time instead of taking the clock. A Python model may be a frozen dataclass,
    which the runtime must never mutate, so the value is written back only when the
    model accepts it and is otherwise remembered in the ledger — which the item
    writer consults on the next write of the same value.
    """
    stored = dynamodb_item.get(attribute.attribute_name)
    if not isinstance(stored, Mapping):
        return
    created_at = stored.get("S")
    if not isinstance(created_at, str) or created_at == "":
        return
    try:
        setattr(item, attribute.python_name, created_at)
    except (AttributeError, TypeError):
        ledger.record(item, created_at)
