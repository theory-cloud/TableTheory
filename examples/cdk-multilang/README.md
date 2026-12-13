# TableTheory CDK Multi-language Demo

Deploys **two DynamoDB tables** and **four Lambdas**:

- one shared application table exercised by Go, Node.js 24, and Python 3.14
- one TTL-driven evidence table with a DynamoDB Streams to S3 archival Lambda

This is the deployable “proof” that the multi-language TableTheory stack can share a single table without drift while
also supporting TTL-based retention pipelines.

> **No AWS account?** The [`local/`](./local/README.md) variant proves the same cross-language no-drift property against
> DynamoDB Local with `bash examples/cdk-multilang/local/run-local.sh` — no credentials or cloud mutation required.

This demo also exercises:

- **Encryption** (KMS envelope, cross-language decrypt)
- **Batching** (BatchWrite + BatchGet)
- **TTL + archival** (DynamoDB TTL, Streams, S3 lifecycle to Glacier)
- **Transactions** (TransactWrite)

## Commands

From the repo root:

- Install deps: `npm --prefix examples/cdk-multilang ci`
- Synthesize: `npm --prefix examples/cdk-multilang run synth`
- Test: `npm --prefix examples/cdk-multilang run test`
- Deploy (writes `cdk.outputs.json`): `AWS_PROFILE=... npm --prefix examples/cdk-multilang run deploy -- --profile $AWS_PROFILE --outputs-file cdk.outputs.json`

After deploy, the stack outputs three Function URLs. The URLs require IAM authentication (`AWS_IAM`), so every request must be SigV4-signed with credentials allowed to invoke the function URL:

```bash
curl --aws-sigv4 "aws:amz:us-east-1:lambda" \
  --user "$AWS_ACCESS_KEY_ID:$AWS_SECRET_ACCESS_KEY" \
  "https://<url-id>.lambda-url.us-east-1.on.aws/?pk=...&sk=..."
```

`scripts/smoke.sh` signs its requests with the exported `AWS_PROFILE` credentials. Endpoints:

- `GET ?pk=...&sk=...`
- `PUT` with JSON body: `{"pk":"...","sk":"...","value":"...","secret":"..."}`

Additional endpoints:

- `PUT /enc` (encryption demo; same payload as `PUT /`)
- `POST /batch` (batch write + batch get): `{"pk":"...","skPrefix":"...","count":3,"value":"...","secret":"..."}`
- `POST /tx` (transaction write): `{"pk":"...","skPrefix":"...","value":"...","secret":"..."}`

## Dependency audit note

The current pin is `aws-cdk-lib@2.279.0`, which publishes bundled `minimatch@11.0.12` and bundled
`brace-expansion@5.1.4`. npm overrides cannot replace these copies because AWS publishes them inside
`aws-cdk-lib`, so the only fix for a copy inside that tarball is an `aws-cdk-lib` upgrade.

There is no accepted finding in `gov-infra/planning/theorydb-visible-npm-audit-findings.json`; the
policy declares none. The pair of entries that used to stand there covered `GHSA-3924-r96c-gp9w`
(covers `11.0.6` - `11.0.9`, fixed at `11.0.10`) on the `minimatch@11.0.9` copy that
`aws-cdk-lib@2.278.0` bundled, and both were retired under their own `remove_when` when the pin moved
to `2.279.0`. Nothing names that advisory any more, and the alert it tracked closes by dependency
state rather than by dismissal.

Non-bundled minimatch copies are fixed by upgrade, never by exception: `ts/package.json` pins minimatch
to exactly `11.0.10` through its `overrides` block, and `cross-spawn` to `7.1.2`.

`scripts/test-npm-audit-policy.sh` is the guard that keeps this state honest. It asserts the graph
directly and fails closed in every direction:

- `aws-cdk-lib` must be `>= 2.279.0`, with a resolved tarball URL and a `sha512-` integrity hash.
- The bundled `node_modules/aws-cdk-lib/node_modules/minimatch` entry must exist, be marked
  `inBundle: true`, and resolve to `>= 11.0.10` — the version that clears `GHSA-3924-r96c-gp9w`.
  Nothing may except a bundle below it, so a regression is refused on the bundle itself. The bundled
  `brace-expansion` must exist, be `inBundle: true`, and resolve to `>= 5.0.12`.
- No `minimatch` below `11.0.1` may exist anywhere else in the audited lockfiles (the CDK example,
  `ts`, and the contract-tests runners), and the `ts` override plus every `ts` lockfile copy must be
  exactly `11.0.10` — the floor for the copies we do not own and the exact pin for the copies we do
  are separate constants, so a dev-tooling copy at the floor is refused.
- The visible policy must declare no findings. The retired `GHSA-3924-r96c-gp9w` pair, a single
  restored entry, a third entry, a restored `GHSA-g3hv-75wg-m249` entry and a brace-expansion
  reference all fail, and so does a downgrade to a release that ships the affected bundle.
- Malformed lockfiles, manifests, and policies all fail closed.

`scripts/verify-cdk-bundled-minimatch.mjs` holds the installed copy to the advisory's own behaviour
rather than to a version string: it reproduces the `__proto__` cache-poisoning proof against the copy
in `node_modules` and requires the policy to agree with what it observed — a reproduced defect demands
the reviewed, unexpired, visible pair; an absent defect demands no entries at all. A lockfile that
disagrees with the tree therefore fails in whichever direction it disagrees. Its `--self-test` proves
both states, and `scripts/verify-cdk-synth.sh` runs it after `npm ci`.

Synthetic negative controls (an old `10.2.6` bundled or root minimatch, a bundle at `11.0.9`, a
downgrade below the CDK floor, a missing bundled entry, a missing CDK entry or integrity, a bundle that
is not `inBundle`, the retired `11.0.1` `ts` override and lock copy, a vulnerable contract-tests runner
lockfile, a leftover pair, an extra entry and malformed inputs) all fail closed, and the positive
controls keep the floors honest: a runner copy at the floor, a cleared policy over the committed
lockfile, and the `11.0.10` boundary bundle must all pass. If a future `aws-cdk-lib` release regresses
the bundled copy, the fix is another upgrade — an exception would have to be re-reviewed and recorded
deliberately, never added silently to the policy file.

## Smoke test

Runs an end-to-end cross-language check (encryption + batch + tx) and verifies the encrypted attribute is stored as an
envelope in DynamoDB.

```bash
AWS_PROFILE=... bash examples/cdk-multilang/scripts/smoke.sh
```

For a no-AWS cross-language check, use the [`local/`](./local/README.md) variant instead:

```bash
bash examples/cdk-multilang/local/run-local.sh
```

The examples harness also drives the deployed Go, Node and Python handlers and
the archive handler locally, and runs
[`scripts/smoke-local.sh`](./scripts/smoke-local.sh) — the same journeys as
`scripts/smoke.sh` against the runtime interface:

```bash
make examples-local
```

`smoke-local.sh` needs `CDK_GO_URL`, `CDK_NODE_URL`, `CDK_PY_URL` and
`TABLE_NAME`, which the harness supplies. Its named gap is deployed-stack smoke:
Function URL IAM authentication, the deployed tables and the deployed stream
event source are not exercised without a real stack.
