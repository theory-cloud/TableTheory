"""Recording the creation time the runtime stamped for a written model value.

An unconditional ``PutItem`` replaces the whole item, so a write cannot observe
the creation time it is about to overwrite. The runtime therefore stamps
``created_at`` from the clock only when the value being written carries no
creation time, and it records the value it stored so a later write of that same
model value carries it back.

Go records it by writing the stored value into the model struct and TypeScript by
writing it into the caller's object. A Python model is frequently a frozen
dataclass, which the runtime must never mutate, so the record lives here
instead: keyed by the model value the write was given, held weakly so an entry
disappears with the value it describes.
"""

from __future__ import annotations

import weakref
from typing import Any


class CreatedAtLedger:
    """Remembers the creation time this table stored for a model value.

    A ledger is per table and is shared with the handles derived from it, so a
    value written through ``with_lambda_timeout`` keeps its creation time when it
    is written again through the table it came from, and the other way round.

    Entries are held weakly: a model value that is no longer referenced drops its
    entry with it, so a long-lived table does not accumulate state for values the
    application has finished with. A model value that cannot be weakly
    referenced, or that is unhashable, is not tracked; it is stamped by the clock
    on every write, exactly as before this ledger existed.
    """

    def __init__(self) -> None:
        self._entries: weakref.WeakKeyDictionary[Any, str] = weakref.WeakKeyDictionary()

    def get(self, item: Any) -> str | None:
        """The creation time this table stored when it last wrote ``item``."""
        try:
            return self._entries.get(item)
        except TypeError:
            return None

    def record(self, item: Any, created_at: str) -> None:
        """Remember ``created_at`` as the creation time this table stored for ``item``."""
        try:
            self._entries[item] = created_at
        except TypeError:
            return
