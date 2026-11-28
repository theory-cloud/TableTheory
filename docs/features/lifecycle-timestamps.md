---
title: Lifecycle Timestamps
description: created_at and updated_at roles for lifecycle attributes across Go, TypeScript, and Python.
---

# Lifecycle Timestamps

`created_at` and `updated_at` are the canonical lifecycle timestamp roles. They
identify the creation and last-update attributes in the model contract. Go,
TypeScript, and Python populate these fields in their shared P0 write paths:

- **opt-in only.** A field is managed when it carries the role — Go
  `theorydb:"created_at"`, TypeScript `roles: ['created_at']`, Python
  `roles=["created_at"]`. Nothing is inferred from a field or attribute name, so
  a column that is *called* `CreatedAt` but was never opted in belongs to your
  model and is stored exactly as you set it;
- create/save writes populate `created_at` and `updated_at` with the same write
  timestamp;
- **`created_at` is written once.** A write that carries a creation time keeps
  it, so a read-modify-write round trip or a reused model never restamps the
  item it did not create;
- update writes preserve `created_at` and advance `updated_at`;
- a failed conditional update does not advance `updated_at`.

Removing name-based inference in Go was a breaking change with a migration note;
see [the v7 migration guide](../migration/v7.md).

The update rule includes model-shaped explicit-field transaction updates: Go
`TransactionBuilder.Update`, TypeScript `item` + `fields` transaction actions,
and Python `TransactUpdate`. Raw expressions and update-builder callbacks are
low-level escape hatches and mutate lifecycle fields only when the caller asks.

The [lifecycle P0 fixture](https://github.com/theory-cloud/tabletheory/blob/main/contract-tests/scenarios/p0/03-lifecycle-created-updated.yml)
tracks the shared contract shape and expected timestamp ordering across all
three runtimes.

## Go

```go
type Note struct {
    PK        string    `theorydb:"pk"          json:"pk"`
    SK        string    `theorydb:"sk"          json:"sk"`
    Body      string    `json:"body"`
    CreatedAt time.Time `theorydb:"created_at"  json:"created_at"`
    UpdatedAt time.Time `theorydb:"updated_at"  json:"updated_at"`
}

n := &Note{PK: "USER#1", SK: "NOTE#welcome", Body: "Hi."}
db.Model(n).Create()
// n.CreatedAt and n.UpdatedAt are populated by the Go runtime.
```

## TypeScript

```typescript
const Note = defineModel({
  name: 'Note',
  table: { name: 'notes_contract' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort:      { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK',        type: 'S', roles: ['pk'] },
    { attribute: 'SK',        type: 'S', roles: ['sk'] },
    { attribute: 'body',      type: 'S' },
    { attribute: 'createdAt', type: 'S', roles: ['created_at'] },
    { attribute: 'updatedAt', type: 'S', roles: ['updated_at'] },
  ],
});

await db.create('Note', { PK: 'USER#1', SK: 'NOTE#welcome', body: 'Hi.' });
// createdAt and updatedAt are written by the TypeScript runtime.
```

## Python

```python
@dataclass(frozen=True)
class Note:
    pk:         str = theorydb_field(name="PK", roles=["pk"])
    sk:         str = theorydb_field(name="SK", roles=["sk"])
    body:       str = theorydb_field()
    created_at: str = theorydb_field(name="createdAt", roles=["created_at"], default="")
    updated_at: str = theorydb_field(name="updatedAt", roles=["updated_at"], default="")
    version:    int = theorydb_field(roles=["version"], default=0)

model = ModelDefinition.from_dataclass(Note, table_name="notes_contract")
table = Table(model, client=client)

table.put(Note(
    pk="USER#1",
    sk="NOTE#welcome",
    body="Hi.",
))

note = table.get("USER#1", "NOTE#welcome")
table.update(
    "USER#1",
    "NOTE#welcome",
    {"body": "Edited."},
    expected_version=note.version,
)
```

## Composes with optimistic locking

On successful versioned writes, `updated_at` advances alongside the `version`
role. A version conflict aborts the write — neither version nor `updated_at`
advances. In Python, pass `expected_version=` to `Table.update` for this
high-level guarded update shape.

## Composes with TTL

`updated_at` does **not** influence the TTL attribute. TTL is computed from the field with the `ttl` role, independent of when the item was last touched. If you want "extend TTL on every write," update the TTL field explicitly in your write path.

## Writing an item that already exists

A DynamoDB `PutItem` replaces the whole item, so a write cannot observe the
creation time it is about to overwrite. The runtime therefore stamps
`created_at` from the clock only when the model being written carries no
creation time, and records what it wrote:
Go writes the stored value back into the model struct and TypeScript into the
caller's object. A Python model is often a frozen dataclass, which the runtime
never mutates: it writes the value back only when the model accepts it and
otherwise remembers the stamp for that model value, so replaying the same value
keeps its creation time without the model becoming mutable.
That makes the common shapes write-once:

- write a fresh model, read it back, modify it, write it again — the creation
  time survives;
- reuse the same model value across writes, with no read in between — the
  creation time survives, in every runtime;
- use the conditional create (`Create()` / `ifNotExists`), which fails when the
  item already exists, when write-once must be guaranteed rather than observed.

Constructing a *new* model with an empty `created_at` and putting it over an
existing item **is** a creation as far as the runtime can tell. Read the item
first when you mean to update it.

## Anti-patterns

- **Don't set `created_at` or `updated_at` manually in high-level create/update paths.** The runtime owns
  lifecycle fields on those paths; caller-supplied lifecycle timestamp fields are rejected on update rather
  than written through.
- **Don't rename a column to dodge the runtime.** A field named `CreatedAt` is not
  managed unless you tag it; renaming to `RowCreatedAt` was only ever necessary
  while inference existed.
- **Don't rely on `created_at` for tie-breaking equal-version writes.** Use the version role; that's what it's for.

## Related

- [Optimistic Locking](optimistic-locking.md) — the `version` field that composes with these timestamps
- [TTL](ttl.md) — separate timestamp axis governed by its own role
- [Contract Scenarios](../reference/contract-scenarios.md) — the full lifecycle-timestamps specification
