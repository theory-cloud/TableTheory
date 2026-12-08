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

The current pin is `aws-cdk-lib@2.278.0`, which publishes bundled `minimatch@11.0.9` and bundled
`brace-expansion@5.0.13` (the fixed version for the three brace-expansion advisories earlier `aws-cdk-lib` releases
shipped). npm overrides cannot replace these copies because AWS publishes them inside `aws-cdk-lib`, so the only fix is
an `aws-cdk-lib` upgrade.

The bundled `minimatch@11.0.9` carries `GHSA-3924-r96c-gp9w` (fixed in `11.0.10`), and `aws-cdk-lib@2.278.0` is the
newest published release — npm's only offered remedy is a downgrade to `2.277.0`, which fails the `2.278.0` floor guard
below and re-opens `GHSA-g3hv-75wg-m249`. One visible, expiring exception therefore stands in
`gov-infra/planning/theorydb-visible-npm-audit-findings.json`: the bundled leaf finding plus npm's derived `aws-cdk-lib`
parent entry for that same copy, expiring **2026-12-14**, authorized by the Option A R2 operator decision recorded at
`factory-receipts/waves/2026-12-06-remediation-wave/m3-tt-operator-decision-r2.md` (milestone M3-TT, THE-3762). No
other advisory or package may be excepted; the pair is one risk that npm reports twice.

Non-bundled minimatch copies are fixed by upgrade, never by exception: `ts/package.json` pins minimatch to exactly
`11.0.10` through its `overrides` block, and `cross-spawn` to `7.1.2`.

`scripts/test-npm-audit-policy.sh` is the guard that keeps this state honest. It asserts the graph directly and fails
closed in every direction:

- `aws-cdk-lib` must be `>= 2.278.0`, with a resolved tarball URL and a `sha512-` integrity hash.
- The bundled `node_modules/aws-cdk-lib/node_modules/minimatch` entry must exist, be marked `inBundle: true`, and
  resolve to `>= 11.0.1`; the bundled `brace-expansion` must exist, be `inBundle: true`, and resolve to `>= 5.0.12`.
- No `minimatch` below `11.0.1` may exist anywhere in the audited lockfiles (the CDK example, `ts`, and the
  contract-tests runners), and the `ts` override plus every `ts` lockfile copy must be exactly `11.0.10` — the floor
  and the exact pin are separate constants, so a dev-tooling copy at the floor is refused.
- The visible policy must declare exactly the authorized `GHSA-3924-r96c-gp9w` pair with status
  `upstream-bundled-pending-fix` and expiry `2026-12-14`. A third entry, a missing entry, a different advisory, a
  non-visible entry, and any restored `GHSA-g3hv-75wg-m249` entry all fail.
- Once the bundled copy reaches `11.0.10` the policy must declare nothing, so the exception cannot outlive the bundle
  it covers.
- Malformed lockfiles, manifests, and policies all fail closed.

Synthetic negative controls (an old `10.2.6` bundled or root minimatch, a missing bundled entry, a missing CDK entry or
integrity, a bundle that is not `inBundle`, the retired `11.0.1` `ts` override and lock copy, a vulnerable contract-tests
runner lockfile, an extra or missing visible entry, a drifted expiry, and malformed inputs) all fail closed, and the
positive controls keep the floor and the removal path honest: a runner copy at the floor and a fixed bundle with a
cleared policy must both pass. When AWS publishes a future bundle, take the version bump, delete the visible entries and
update the guard's floor — do not add a second exception or an allowlist suppression to mask a non-bundled advisory.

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
