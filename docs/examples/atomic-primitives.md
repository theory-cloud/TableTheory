---
title: Atomic Primitives and Opt-In Timestamps
description: A runnable Go example that asserts all three behaviours against DynamoDB Local.
---

# Atomic Primitives and Opt-In Timestamps

[`examples/atomic-primitives/main.go`](https://github.com/theory-cloud/tabletheory/blob/main/examples/atomic-primitives/main.go)
is a runnable example that exercises the three behaviours this release adds or
fixes, in one item, against a real DynamoDB Local endpoint — no mocks:

1. **Managed timestamps are opt-in.** The model tags `created_at` and
   `updated_at`; its `OwnedAt` column is a `time.Time` that is deliberately
   **not** tagged, and is stored exactly as the application sets it.
2. **`created_at` is written once.** The example creates the item, reads it back,
   modifies it and writes it again; the creation time survives the second write
   while `updated_at` advances.
3. **`increment` and `advance`.** Three increments return `1`, `2`, `3`, and an
   `advance` that proposes an earlier value is a reported no-op that leaves the
   floor where it was.

Every claim is asserted in the example, so it fails rather than prints when the
runtime drifts:

```text
timestamps: created_at_kept=true updated_at_advanced=true owned_at_kept=true
increment: sequence=[1 2 3]
advance: first=true backward_no_advance=true held=1767225600
OK: TableTheory opt-in timestamps, atomic increment and monotonic advance against DynamoDB Local
```

## Run it

```bash
make docker-up
DYNAMODB_ENDPOINT=http://localhost:8000 go run ./examples/atomic-primitives
```

The example is registered in the local examples harness, so
`make examples-local` runs it too and asserts the exact lines above against the
checked-in DynamoDB Local profile.

## Related

- [Atomic Primitives](../features/atomic-primitives.md) — the primitive contract
- [Lifecycle Timestamps](../features/lifecycle-timestamps.md) — the opt-in timestamp contract
- [Migrating to v7](../migration/v7.md) — the breaking change this example relies on
