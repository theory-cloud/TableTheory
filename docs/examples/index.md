---
title: Examples
---

# Examples

Use these examples when you want a runnable proof before adapting a model to your application.

## Local onboarding

- [Local examples harness](./local-harness.md) — one command, `make examples-local`, runs every classified example against DynamoDB Local and the pinned KMS/STS/S3/SQS emulators, and fails on skips.
- [Go local quickstart](./go-local-quickstart.md) — two commands, DynamoDB Local, verified CRUD write.
- [TypeScript local example](https://github.com/theory-cloud/TableTheory/blob/main/ts/examples/local.ts) — package-local `npm run example:local` flow.
- [Python getting started](../runtimes/python/getting-started.md) — runtime-native first CRUD flow.

## Cross-language and infrastructure examples

- [CDK multi-language example](./cdk-multilang.md) — Go, TypeScript, and Python sharing one generated table contract.
- [Release-state example](./release-state.md) — write policy and protected-transition patterns.
- [Atomic primitives and opt-in timestamps](./atomic-primitives.md) — managed timestamps written once, an atomic counter, and a monotonic floor, all asserted against DynamoDB Local.
- [All checked-in examples](https://github.com/theory-cloud/TableTheory/tree/main/examples) — source tree for every runnable example.

Examples never bypass the TableTheory contract: they use the canonical tag/role vocabulary, DynamoDB Local for local
validation, and immutable GitHub Release installation paths when they model a consumer app.
