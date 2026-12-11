---
title: Local examples harness
---

# Local examples harness

`make examples-local` runs every classified TableTheory example against local
backends and asserts each one's real outcome. Nothing reaches AWS: the harness
sets its own endpoint overrides and static dummy credentials, and its preflight
refuses to start unless DynamoDB, KMS, STS, S3 and SQS all resolve to loopback
endpoints it owns.

```bash
make examples-local        # run everything that is classified
make examples-local-down   # remove leftover containers/networks from any run
```

## Where the work runs

The gate's commands never execute on the host. `make examples-local` runs them
inside the digest-pinned toolchain image (the same image family the contained
collector uses, resolved from `.github/trust/isolation.json`), in two phases:

1. **provisioning** — the phase that installs packages. It may resolve names,
   because that is what installing needs: `npm ci` for `ts/` and
   `examples/cdk-multilang/`, the TypeScript runtime build, the envelope-key
   round-trip, and the first `go run` that populates the module cache. It claims
   nothing about a row.
2. **execution** — the phase that runs the gate. The resolver is pointed at
   `127.0.0.2`, an address nothing listens on, so a name the run did not declare
   does not resolve at all; the provisioning phase's packages and caches are
   already on disk, so nothing needs a network.

Both phases mount only the checkout and a run-scoped cache tree under
`build/tmp/examples-local/cache` (the same six directories the contained run
materializes in its closure, at the policy's cache path), with `HOME` on a
scratch filesystem. No host home, no container socket and no ambient
credential file are mounted in either phase.

Inside a contained evidence run the same gate runs in one phase: the collector
has already captured the replay closure, so the container executes the gate's
commands with no resolver and no route off the host, and no provisioning run is
needed. `bash scripts/evidence/contained-collect.sh --profile linux-arm64`
produces the recorded evidence.

## Prerequisites

- Docker Engine with Compose v2, either Docker Desktop or a running Colima with
  the `docker` CLI. The backends are a real compose stack; a missing daemon
  stops the run before it starts. *Which* daemon is a decision the harness makes
  per command — see [Which daemon the harness runs on](#which-daemon-the-harness-runs-on).
- `make`, the documented entry point.
- Python 3.11 or newer, available as `python3`. The wrapper's self-test runs on
  the host with it, and `run_examples_local.py` imports `tomllib`, which is
  Python 3.11+.
- The digest-pinned toolchain image family, built once with
  `bash scripts/evidence/build-toolchains.sh`. The Go toolchain, Node 24, Python
  3.14, `uv`, `bash`, `curl` and `jq` the rows need all come from the image, not
  from the host.

No AWS account, AWS credentials or operator-set environment variables are
required: the harness sets its own dummy credentials and loopback endpoint
overrides, and the preflight fails if any SDK endpoint resolves elsewhere.

## Which daemon the harness runs on

A local harness must not depend on which Docker context the last session left
active on the host, and it must not fix that by changing the host's setting. The
harness therefore chooses the daemon **for each command it starts**, through one
resolver — `scripts/contained/docker_profile.py` — that every Docker call site in
the repository uses: `scripts/contained/isolated_run.py`,
`scripts/evidence/build-toolchains.sh`, `scripts/evidence/contained-collect.sh`,
`scripts/evidence/floor-run.sh` and `scripts/local/examples_local_backends.py`.

The model, in five steps:

1. **Discover** every daemon it can reach: the registered `docker` contexts, an
   ambient `DOCKER_HOST`, and the running `colima` profiles, which are often not
   registered as contexts at all.
2. **Ask, never trust a name.** Each daemon's architecture is read from that
   daemon. A context called `colima-amd64` is only known to be amd64 because
   `docker --host <endpoint> info --format '{{.Architecture}}'` on it said so.
3. **Select exactly one** daemon of the architecture the proof needs — the
   architecture the proof profiles declare in
   `scripts/evidence/validation-gates.json` (`linux`/`arm64` for all five), or the
   host's native architecture when they declare none. It refuses, printing the
   table of what it saw, when there is none or when several distinct daemons would
   need a human to choose. An explicit `DOCKER_HOST` wins and is verified the same
   way, so a caller who names an x86_64 daemon is refused rather than quietly
   given a different one.
4. **Apply per command.** The selection reaches only the processes the harness
   starts: `DOCKER_HOST` in that command's environment, with `DOCKER_CONTEXT`,
   `DOCKER_TLS_VERIFY` and `DOCKER_CERT_PATH` cleared so a stale context or TLS
   pair cannot outrank or contradict it. A Python call site passes that environment
   explicitly; a shell caller (`build-toolchains.sh`, `contained-collect.sh`,
   `floor-run.sh`) evaluates the resolver's line as `eval "export …"`, so the
   endpoint is *exported* to the Docker commands it starts rather than assigned to
   a shell variable of the same name — an unexported assignment would leave those
   commands on the host's current context while the log named the selected daemon.
   The harness never runs
   `docker context use`, `colima start` or `colima stop`, and writes no file
   outside its own run scratch — so an operator's `~/.docker/config.json` and
   their running colima profiles are unchanged afterwards.
5. **Say what it used.** Every run's log names the selected endpoint, its server
   architecture and how it was chosen:

   ```
   docker-profile: DOCKER_HOST=unix:///Users/me/.colima/default/docker.sock architecture=arm64 chosen=discovered (required=arm64 from the proof profiles; discovered as context:colima; host native=arm64)
   ```

The host's *current* context is deliberately not an input to the decision: that
is what made the old behaviour depend on session order, and reading it again
would too. The architecture is the input.

### When the resolver refuses

A refusal is the harness working. It exits 1, prints nothing on stdout, and
prints the daemons it saw on stderr:

```
docker-profile: refuse to select a docker daemon: no reachable daemon reports the
required architecture arm64; the proof profiles are bound to it and this harness
will not produce them under emulation
docker-profile: what was discovered:
  SOURCE  NAME          ENDPOINT                                       ARCH
  context colima-amd64  unix:///Users/me/.colima/amd64/docker.sock     amd64
```

What a steward does **not** do: run `docker context use`, `colima start` or
`colima stop`, edit `~/.docker/config.json`, or start a profile the resolver did
not see. Each of those changes the host, and the point of the model is that the
selection is the harness's decision rather than the host's state.

What a steward does, in order:

1. Read the table. If the daemon the proof needs is there and only the choice was
   ambiguous (two distinct arm64 daemons), name the one this run should use:
   `DOCKER_HOST=unix:///... make examples-local`. That is an explicit selection,
   it is verified like any other, and the log says `chosen=explicit`.
2. If the daemon is not in the table at all, it is not running. Starting it is an
   operator decision on the operator's host, not a harness step: ask, and say
   which profile is needed and why.
3. If the table shows no daemon of the required architecture at all, that is a
   finding to report — with the table — rather than something to work around. A
   proof produced under emulation is not the proof the profile claims, and the
   container's own probe cannot see the difference.

`python3 scripts/contained/docker_profile.py show` prints the selection and the
reasoning without starting anything, which is the cheapest way to answer "which
daemon would this run use, and why".

## What the harness owns

| Piece | Where it lives |
| --- | --- |
| Local profile | `scripts/local/docker-compose.yml` — digest-pinned DynamoDB Local, moto (KMS + STS, and the reconcile row's S3 notifications + SQS), s3proxy and ElasticMQ; the Lambda runtime image pins live in the manifest under `profile.lambda.images` |
| Classification manifest | `scripts/local/examples-local.json` |
| Harness | `scripts/local/run_examples_local.py` |
| Endpoint-resolution preflight | `scripts/local/cmd/examples-local-preflight` |
| Lambda runtime driver | `scripts/local/lambda_runtime.py` |
| In-container Lambda preflight | `scripts/local/cmd/examples-local-lambda-preflight` |
| Payment and Lambda fixtures | `scripts/local/cmd/examples-local-payment-fixtures` (provisions tables, seeds rows, and configures the moto S3 notification) |
| Real DynamoDB Streams reader | `scripts/local/cmd/examples-local-stream-event` (with `scripts/local/internal/streams`) |
| KMS key provisioning and round-trip | `scripts/local/cmd/examples-local-kms-key` |
| Evidence gate | `examples-local` in `scripts/evidence/validation-gates.json` (run by `make examples-local`, verified in CI) |

The harness sets this environment for every child process and unsets anything
that could redirect it: every inherited `AWS_*` variable (`AWS_PROFILE`,
`AWS_SESSION_TOKEN`, an inherited `AWS_ENDPOINT_URL_KMS`, and so on) and the
proxy variables `HTTP_PROXY`, `HTTPS_PROXY`, `ALL_PROXY` and `NO_PROXY` in both
cases, so no child request can be routed through an inherited proxy.

```bash
AWS_REGION=us-east-1
AWS_DEFAULT_REGION=us-east-1
AWS_ACCESS_KEY_ID=dummy
AWS_SECRET_ACCESS_KEY=dummy
AWS_EC2_METADATA_DISABLED=true
AWS_CONFIG_FILE=/dev/null
AWS_SHARED_CREDENTIALS_FILE=/dev/null
AWS_ENDPOINT_URL=http://127.0.0.1:<dynamodb-port>
AWS_ENDPOINT_URL_DYNAMODB=http://127.0.0.1:<dynamodb-port>
DYNAMODB_ENDPOINT=http://127.0.0.1:<dynamodb-port>
AWS_ENDPOINT_URL_KMS=http://127.0.0.1:<moto-port>
KMS_ENDPOINT=http://127.0.0.1:<moto-port>
AWS_ENDPOINT_URL_STS=http://127.0.0.1:<moto-port>
STS_ENDPOINT=http://127.0.0.1:<moto-port>
AWS_ENDPOINT_URL_S3=http://127.0.0.1:<s3proxy-port>
S3_ENDPOINT=http://127.0.0.1:<s3proxy-port>
AWS_ENDPOINT_URL_SQS=http://127.0.0.1:<elasticmq-port>
SQS_ENDPOINT=http://127.0.0.1:<elasticmq-port>
```

`AWS_ENDPOINT_URL_<SERVICE>` is the AWS-standard override the SDKs resolve;
`DYNAMODB_ENDPOINT`, `KMS_ENDPOINT`, `S3_ENDPOINT` and the other aliases are the
conventions the examples already read. `AWS_ENDPOINT_URL` keeps the multi-tenant
entrypoint, which reads it, on the DynamoDB profile. The ports are not fixed:
the harness reads them back from Docker after the stack starts (see
"Isolation" below).

The default S3 and SQS endpoints are s3proxy and ElasticMQ. The
`examples/payment/lambda/reconcile` row alone points its fixture and function
container at the profile's moto container: moto S3 delivers real bucket
notifications and moto SQS receives them. Every other S3 row keeps s3proxy, so
the SigV4-enforcing default and its existing assertions are unchanged.

The harness also strips inherited `USER`, `ORG_ID`, `FACETHEORY_CACHE_TABLE_NAME`
and `KMS_KEY_ARN`. Rows that need a deterministic identity set their own runtime
values (the notes transcript uses `USER=harness-user`, the contacts transcript
uses `ORG_ID=org-harness`, and the FaceTheory cache demo uses its default table
name). `KMS_KEY_ARN` is provisioned fresh per run.

## Preflight

The run stops before any example if:

- Docker is unavailable (the profile is a real compose stack, not an optional
  convenience);
- DynamoDB Local, moto, s3proxy or ElasticMQ does not answer;
- any of DynamoDB, KMS, STS, S3 or SQS resolves to an empty endpoint, to a
  non-loopback host, or to anything other than the profile endpoint the harness
  started;
- the resolved credentials are not the static dummy keys;
- the HTTP example port or the cross-language container port is already in use;
- a service does not speak its AWS protocol: the preflight issues a real
  `ListTables` (DynamoDB), `ListKeys` (KMS), `GetCallerIdentity` (STS),
  `ListBuckets` (S3, path-style) and `ListQueues` (SQS);
- the Lambda function container resolves an SDK endpoint anywhere but the
  profile, sees credentials other than the dummy static keys, fails a backend
  protocol probe, or resolves a real AWS hostname;
- the local KMS cannot wrap and unwrap a data key with the framework's
  `EncryptionContext`.

Before the first row, the harness installs any missing JavaScript toolchain from
the checked-in lockfiles: `ts/` (for `tsx` and the TypeScript runtime) and
`examples/cdk-multilang/` (the Node reader resolves `@aws-sdk/client-dynamodb`
from that example's own dependency tree). It then creates one KMS key with
`examples-local-kms-key`, which also performs a real `GenerateDataKey`/`Decrypt`
round-trip, and exports the key ARN to the rows that need it.

## Isolation

Every run gets a private Docker identity:

- the compose project is `tabletheory-examples-local-<10 hex>`, computed from
  the resolved checkout path and a run id (random per run; `--run-id` makes it
  reproducible for debugging);
- every service publishes an ephemeral loopback port (`127.0.0.1::<container
  port>`); the harness reads the assigned host port back with
  `docker compose port` and exports it to the examples;
- the harness removes its own containers and network in a `finally` block, and
  `make examples-local-down` (`--cleanup`) removes leftovers from any checkout.

Two harness instances on one host therefore never share a container, a network
or a port. That matters in this workspace: an implementer and a reviewer run
the harness from different checkouts at the same time. The regression test
`ConcurrencyIsolationTests` starts two real profiles concurrently and asserts
that the second one neither recreates nor removes the first one's container,
that the endpoints differ, and that the first database still answers after the
second stack is torn down.

`examples/cdk-multilang/local/run-local.sh` also starts its own throwaway
DynamoDB Local. Without `CDK_LOCAL_PORT` it now publishes an ephemeral port and
discovers it, so a hand run cannot collide either.


## Emulator decision (T3)

The profile uses one permissively licensed, maintained emulator per service.
Each candidate below was trialed with the Go SDK v2 at the versions this module
pins, against a real container, before it was chosen.

| Service | Choice | Licence | Image pin | What the trial proved | Fidelity limits | Class |
| --- | --- | --- | --- | --- | --- | --- |
| KMS | moto 5.2.5 | Apache-2.0 | `motoserver/moto@sha256:59a1965d845249b04def37a0e2565f9cc6c44543cb89b68e90f28f344b3b0d1a` | `CreateKey`, `GenerateDataKey` (AES-256, `EncryptionContext`) and `Decrypt` round-trip; a mismatched context is refused; `examples/encryption` ran end to end with real envelope crypto | No HSM, no key-policy/IAM/grant enforcement, no cross-account semantics; key material is in process memory. `GenerateDataKey`/`Decrypt`/`CreateKey` and context binding are real | `L2` |
| STS | moto 5.2.5 | Apache-2.0 | same image as KMS | `AssumeRole` returned credentials with an expiration | Synthetic credentials; no trust-policy or IAM evaluation, any role ARN is accepted, session policies/tags are not enforced | `L2` |
| S3 | s3proxy (`gaul/s3proxy`, commit `c7d5140`) | Apache-2.0 | `andrewgaul/s3proxy@sha256:1f8915c2b4a8af22bf1fc191500f242974a458c457391b5788f9107544273dc3` | SigV4 with the harness's dummy identity; `CreateBucket`, `PutObject`, `GetObject`, `ListObjectsV2` | No IAM/bucket policies, no Object Lock; versioning, multipart and checksum enforcement are partial. s3proxy has no event notifications; the reconcile row uses the profile's moto S3 for a real bucket notification to moto SQS (see "S3 notifications") | `L2` |
| SQS | ElasticMQ 1.7.1 | Apache-2.0 | `softwaremill/elasticmq-native@sha256:e4580ab9ad1bd5cd37b4ba04911bc5ccc8cd2d9ab4de56ece65acee71c24e05c` | `CreateQueue`, `SendMessage`, `ReceiveMessage`, `DeleteMessage` | In-memory queues; no IAM policies, cross-account access or SNS/EventBridge subscriptions. Polling delivery is real, so a later SQS polling example can be `L2`; managed event-source-mapping delivery remains `L3` | `L2` |

Evaluated and rejected:

- **LocalStack** — excluded. The `localstack/localstack` repository is archived
  (2026-03-23), and the current documentation makes a `LOCALSTACK_AUTH_TOKEN`
  mandatory to start the container: the token is a per-user or workspace
  credential from the LocalStack web app, and startup fails without it. That is
  an operator account credential and a network activation dependency, which the
  no-real-AWS/no-operator-configuration rules forbid. It also cannot start
  unauthenticated. Source: <https://docs.localstack.cloud/getting-started/auth-token/>.
- **local-kms** 3.11.7 (MIT) — passed the same `CreateKey`/`GenerateDataKey`/
  `Decrypt` trial and the mismatched-context refusal, but its stable image is
  from 2023-10 while the current `latest` tag is `4.0.0-alpha.1` (2026-02). A
  maintained KMS in moto was preferred over an alpha line.
- **moto S3 as the default** — passed the same put/get/list trial, but s3proxy
  was chosen as the default S3 backend for a dedicated, SigV4-enforcing service
  with a filesystem backend. moto S3 is used for the one capability s3proxy
  lacks: real bucket notifications to SQS (see "S3 notifications").

DynamoDB Local predates this decision (T1) and is now digest-pinned
(`amazon/dynamodb-local@sha256:7ef4a2c45b58c2901e70a4f28e0953a422c2c631baaaf5e2c15e0805740c7752`,
tag `3.1.0`).

Every image in the profile is pinned by digest, and the manifest validation
fails if a tag-only image, a fixed host port, a fixed container name or a fixed
compose project name is introduced. The tags that produced the current digests
are `amazon/dynamodb-local:3.1.0`, `motoserver/moto:5.2.5`,
`andrewgaul/s3proxy:master` and `softwaremill/elasticmq-native:1.7.1`. The
Lambda runtime images follow the same rule and are pinned in the manifest too;
their tags, digests and refresh procedure are in the next section.

## DynamoDB Streams and S3 notifications

DynamoDB Local implements DynamoDB Streams on the pinned digest
(`amazon/dynamodb-local:3.1.0`). The harness enables a `NEW_AND_OLD_IMAGES`
stream on the table (`CreateTable` with a stream specification, or
`UpdateTable` on an existing table), takes the stream ARN from
`DescribeTable.LatestStreamArn`, and reads records with `DescribeStream`,
`GetShardIterator` (`TRIM_HORIZON`) and `GetRecords`
([DynamoDB Streams API](https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_Operations_Amazon_DynamoDB_Streams.html)).
`scripts/local/internal/streams` performs the read;
`scripts/local/cmd/examples-local-stream-event` performs the real write (and,
for the archive row, a real delete) and emits the Lambda event shape. No record
is derived from a stored item.

The record's event id, sequence number, keys, images and stream ARN all come
from the stream. The Streams API record has no `eventSourceARN`; AWS Lambda adds
the stream ARN when an event source mapping invokes the function
([Lambda and DynamoDB Streams](https://docs.aws.amazon.com/lambda/latest/dg/with-ddb.html)),
so the reader fills it from the stream ARN `DescribeTable` reported. That is the
ARN the function would see from the real table.

Local deviations, handled explicitly:

- **Stream ARN region.** The pinned DynamoDB Local reports stream ARNs in the
  `ddblocal` region and account `000000000000`, and its records carry
  `"awsRegion": "ddblocal"`. The harness does not rewrite the ARN or the region:
  the value is what the local table reports. `ListStreams` returns the
  `Streams` key; that is also the AWS-documented response shape
  ([ListStreams](https://docs.aws.amazon.com/amazondynamodb/latest/APIReference/API_streams_ListStreams.html)),
  so no workaround is needed.
- **TTL deletion.** DynamoDB Local does not run the TTL sweeper. The archive row
  performs a real `DeleteItem` on an item whose TTL attribute is in the past and
  reads the resulting `REMOVE` record. DynamoDB documents that a TTL-deleted
  item's record carries `userIdentity.type = "Service"` and
  `userIdentity.principalId = "dynamodb.amazonaws.com"`
  ([DynamoDB Streams and TTL](https://docs.aws.amazon.com/amazondynamodb/latest/developerguide/time-to-live-ttl-streams.html));
  the reader adds exactly that field to the real `REMOVE` record. Every other
  field stays the stream's, and the row separately reads the stored item back
  and asserts the record's `OldImage` equals it. The TTL expiry itself is the
  harness delete, not a TTL sweep.
- **Delivery.** The harness polls the stream and invokes the handler; AWS
  Lambda's event source mapping performs that polling in a deployment. That is
  the named `L2` fidelity limit, not a fabricated record.

S3 notifications use the profile's moto S3 and moto SQS (not s3proxy, which has
no notifications). The fixture configures a queue notification for
`s3:ObjectCreated:*`, drains and records the `s3:TestEvent` AWS sends when a
notification is configured, puts the CSV, and reads the delivered
`ObjectCreated:Put` record from the queue. The record's `eventName` has no
`s3:` prefix; only the configuration event name does
([S3 event message structure](https://docs.aws.amazon.com/AmazonS3/latest/userguide/notification-content-structure.html)).
The object key in the record is URL-encoded, and the reconcile handler decodes
it before the object read, as the same documentation requires.

moto deviations on the notification record: `sequencer`, `userIdentity`,
`requestParameters` and `responseElements` are omitted. The handler consumes
the bucket, key, size and ETag, and the harness asserts `eventVersion 2.1`,
`eventSource aws:s3`, `eventName ObjectCreated:Put`, `s3SchemaVersion 1.0`, the
bucket name/ARN, the decoded key, the size and the ETag. The SQS message id and
the dropped `s3:TestEvent` id are reported in the row output, so the delivery is
traceable. The harness, not an S3 event source, polls the queue and invokes the
handler: that is the row's `L2` limit; the notification and object are real.

## Lambda handlers (T4a)

Every handler is built with its real toolchain and started in the official AWS
Lambda runtime image, which embeds the Runtime Interface Emulator (RIE). The
harness invokes `POST /2015-03-31/functions/function/invocations` with a real
event payload; no handler is called in process.

| Runtime | Image | Tag | Digest (multi-arch index) | Pinned | Handler build |
| --- | --- | --- | --- | --- | --- |
| Go | `public.ecr.aws/lambda/provided` | `al2023` | `public.ecr.aws/lambda/provided:al2023@sha256:2dc0f1f26731018b369932201d1dac295edd1730d1280f194486ae093ac39798` | 2026-11-01 | `GOOS=linux GOARCH=<docker server arch> CGO_ENABLED=0 go build`, mounted as `/var/task/bootstrap` |
| Node | `public.ecr.aws/lambda/nodejs` | `24` | `public.ecr.aws/lambda/nodejs:24@sha256:8466f17dcfbec19afcfefff53964fac7bc3f7975fa132d5fd74dce53004827d0` | 2026-11-01 | esbuild bundle of the `.ts` entrypoint, mounted as `/var/task/handler.js` |
| Python | `public.ecr.aws/lambda/python` | `3.14` | `public.ecr.aws/lambda/python:3.14@sha256:51985f11b2fb1949619bda27d121f38ef7d4db64423ca6189ab1d7e632527d27` | 2026-11-01 | the checked-in handler plus a verbatim copy of `py/src/tabletheory_py`, mounted at `/var/task` |

These are the multi-arch (index) digests: the same pin resolves the arm64 and
amd64 child manifests, so an Apple-silicon host and the Linux CI runner run the
same published image. The reference exists in exactly one place:
`scripts/local/examples-local.json` under `profile.lambda.images`, as `tag`,
`digest` and `pinned`. `lambda_runtime.py` names no image itself and refuses a
reference that is not `tag@sha256:...`, and the manifest validation rejects a
tag-only image, a malformed tag or a missing pin date. The mutation self-test
also fails if this table and the manifest disagree.

To refresh a digest deliberately:

1. Confirm the tag still names the runtime the examples target (`provided:al2023`,
   `nodejs:24`, `python:3.14`); a runtime-version bump is a separate change that
   also updates the examples and this table.
2. Resolve the multi-arch index digest, not an architecture child digest:
   `docker buildx imagetools inspect public.ecr.aws/lambda/provided:al2023` and
   read the top-level `Digest:` line.
3. Update `profile.lambda.images.<runtime>.digest` and `pinned` (the date) in
   `scripts/local/examples-local.json`, then update this table in the same
   commit.
4. Run `make examples-local` on a Docker/Colima host: the preflight and the T4a
   rows start all three runtime images, so a bad digest fails before any example
   row claims a pass.

The function container joins the run's private compose network, gets a hosts
entry for every profile service, and is started with a closed DNS server
(`127.0.0.2`). Its environment carries the static dummy credentials and the
profile's endpoint overrides. Before any example runs, the harness invokes
`examples-local-lambda-preflight` in the same runtime image; it asserts that
DynamoDB, KMS, STS, S3 and SQS all resolve to the profile, that each backend
answers its real protocol, that only the dummy credentials resolve, and that
`dynamodb.us-east-1.amazonaws.com` does not resolve. A failure stops the run.

Fixture tooling (`scripts/local/cmd/examples-local-payment-fixtures`) provisions
the tables the handlers use and seeds the merchant and user rows through the real
models. `scripts/local/cmd/examples-local-stream-event` performs the real write
(and, for the archive row, a real delete) and reads the resulting record from
the table's DynamoDB stream; the Python handler is fed that record.

| Row | Class | How it is verified | Named gap |
| --- | --- | --- | --- |
| `examples/lambda/main.go` | `L2` | base-account create/get plus partner `AssumeRole` create/get through RIE; unknown-action and unknown-partner refusals | moto STS has no authorization fidelity: no trust policy, external-ID or IAM enforcement |
| `examples/payment/lambda/process` | `L2` | real API Gateway proxy event; merchant policy, idempotency and the atomic payment/transaction/counter write; `403`/`401` refusals; the webhook HTTPS/public-IP rule refuses `https://127.0.0.1` and stores no webhook record | KMS is emulated (no HSM, key policies or grants); the envelope decrypt is real |
| `examples/payment/lambda/query` | `L1` | real API Gateway proxy events for list, detail, summary and export, plus an unauthenticated refusal | none |
| `examples/payment/lambda/reconcile` | `L2` | real moto S3 bucket notification to moto SQS: the `s3:TestEvent` is drained and recorded, the `ObjectCreated:Put` record is read from the queue, the handler reads the real moto S3 object, and settlement and audit rows are stored | the harness, not an S3 event source, polls the queue and invokes the handler; moto omits the optional `sequencer`/`userIdentity`/`requestParameters`/`responseElements` fields |
| `ts/examples/lambda/handler.ts` | `L1` | Node 24 handler reads a seeded item from DynamoDB Local | none |
| `py/examples/lambda_stream_handler.py` | `L2` | real `INSERT` record read from DynamoDB Local Streams after a real write; the Python 3.14 handler logs the decoded note; the row asserts the event id, sequence number and stream ARN | the harness, not a Lambda event source mapping, polls the stream and invokes the handler; stream ARNs carry the `ddblocal` region |

The reconcile handler uses path-style S3 addressing when `AWS_ENDPOINT_URL_S3`
or `S3_ENDPOINT` is set; production AWS keeps virtual-host addressing. The
reconcile row points those variables at moto and the handler URL-decodes the
notification's object key before `GetObject`, per the S3 event-message
documentation. The payment process handler reads `KMS_KEY_ARN` so it can
decrypt the merchant's encrypted fields, which the harness provisions in the
local KMS.

## Blog and cdk-multilang deployed handlers (T4b)

The blog example is its own Go module (`examples/blog/go.mod`) that replaces the
library with `../..`. Its models resolve the SAM template's table names
(`<ENVIRONMENT>-blog-posts`, `-comments`, `-authors`, `-search`; `ENVIRONMENT`
defaults to `dev`), and `cmd/local` provisions and counts those tables. Without
that alignment the handlers wrote to derived names such as `Posts` that the
template never created.

The blog rows never set `BLOG_ALLOW_HEADER_IDENTITY`. The harness mints an HS256
token with the authorizer's `JWT_SECRET`, invokes the **real authorizer** through
the runtime interface to obtain its `authorId`/`role` context, and passes that
context into the real API Gateway proxy event the posts and comments handlers
receive. Every row also asserts the refusal paths:

| Row | Class | How it is verified | Named gap |
| --- | --- | --- | --- |
| `examples/blog/authorizer/main.go` | `L1` | allow with the minted context and `methodArn` policy; missing credential, tampered signature, expired token, `alg=none`, missing subject and missing `JWT_SECRET` are refused | none |
| `examples/blog/cmd/posts/main.go` | `L1` | published/draft create, public list and slug read with draft hiding, owner update and delete, 404 after delete; missing credential, spoofed `X-Author-ID`/`X-Author-Role` headers and non-owner update/delete are refused | none |
| `examples/blog/cmd/comments/main.go` | `L1` | anonymous comment stays pending and unlisted, authenticated comment is auto-approved with the authorizer identity, admin moderation is enforced, non-admin moderation, spoofed role headers and non-owner deletion are refused | none |
| `examples/blog/cmd/local/main.go` | `L1` | provisions and counts the four template-named tables through the real models | none |

The cdk-multilang rows run the **deployed** handler code through the runtime
interface against DynamoDB Local, moto KMS and s3proxy. The Node handler and the
archive handler import the built TypeScript runtime (`ts/dist`), which the
harness builds before bundling them. The Python handler's declared runtime
dependencies (from its `pyproject.toml`) are installed into the task directory
inside the same pinned Python runtime image, so the Linux wheels match the
function container.

| Row | Class | How it is verified | Named gap |
| --- | --- | --- | --- |
| `examples/cdk-multilang/lambdas/go/main.go` | `L2` | Function URL PUT/GET, batch, transaction, `405`/`400`/`404` refusals, raw envelope check | KMS is emulated |
| `examples/cdk-multilang/lambdas/node/handler.ts` | `L2` | reads and decrypts the Go-written item, batch with `lang=ts`, transaction, refusals, envelope check | KMS is emulated |
| `examples/cdk-multilang/lambdas/python/handler.py` | `L2` | encrypted PUT/GET, batch with `lang=py`, transaction, refusals, envelope check | KMS is emulated |
| `examples/cdk-multilang/lambdas/archive/handler.ts` | `L2` | a real `REMOVE` record read from DynamoDB Local Streams after a real write/read/delete drives the handler; a real `MODIFY` record proves the skip path; the archive object is written to s3proxy, read back, and its real event id, stream ARN, TTL value and image are asserted | the harness, not a Lambda event source mapping, polls the stream and invokes the handler; DynamoDB Local has no TTL sweeper, so the harness performs the delete and adds the documented TTL service identity to the real record; stream ARNs carry the `ddblocal` region |
| `examples/cdk-multilang/scripts/smoke.sh` | `L3` | `scripts/smoke-local.sh` drives the same journeys (encrypted PUT via Go, GET via Node/Python, raw envelope, batch, transaction) against the locally run handlers, and the row drives the archive handler with a real DynamoDB stream `REMOVE` record | deployed-stack subject (docs/125); only Function URL IAM policy authentication is not evaluated locally (docs/125 IAM policy evaluation) |
| `examples/cdk-multilang/bin/app.ts` | `I` | synthesizes the real CDK app from two working directories with dummy credentials and a dead AWS endpoint; both templates are identical, contain no host path or fixed account id, and assert function runtimes, tables, TTL/stream, three IAM Function URLs, KMS and bucket lifecycle | infrastructure only |

`CDK_SYNTH_NO_BUNDLING=1` is a harness-only switch in `bin/app.ts`: it sets the
`aws:cdk:bundling-stacks` context to `[]` so a shape assertion does not need the
Go/Node/Python bundling toolchains or network. A deploy never sets it. The
template comparison covers the two runs byte-for-byte at the JSON level, so an
absolute path or account lookup that leaked into the template fails the row.

The local S3 client in the archive handler switches to path-style addressing
only when `AWS_ENDPOINT_URL_S3`/`S3_ENDPOINT` is set; the deployed client keeps
virtual-host addressing. The Python handler does the same for its DynamoDB and
KMS clients when the profile's endpoint variables are present.

## Discovery

Entrypoints are discovered from the tree, not from a hand-maintained list:

- `examples/**/*.go` that declares `func main` is a Go entrypoint (`func main`
  is the marker; path conventions do not apply to Go);
- a `.sh` file under `examples/`, `ts/examples/` or `py/examples/` is a shell
  runner;
- files under `examples/`, `ts/examples/` and `py/examples/` with a runtime
  suffix (`.ts`, `.mts`, `.cts`, `.js`, `.mjs`, `.cjs`, `.py`) are runtime
  entrypoints, so a `.ts` or `.py` file under `examples/` cannot hide from
  classification;
- any other executable file under those trees is a runner.

These are not entrypoints, and discovery skips them by documented convention:

| Rule | Covers |
| --- | --- |
| `node_modules`, `cdk.out`, `dist`, `vendor`, `__pycache__`, `.venv` | dependency trees and build output |
| `lib/` | support modules inside an example, such as the CDK constructs in `examples/cdk-multilang/lib` |
| `test/`, `tests/`, `*.test.*`, `*.spec.*`, `*_test.*` | tests and test fixtures |
| first lines contain `Code generated ... DO NOT EDIT` | generated output such as `examples/cdk-multilang/local/generated-table.ts` |

`bin/` is deliberately not excluded: `examples/cdk-multilang/bin/app.ts` is the
CDK app entrypoint and is classified like any other runtime file.

The run fails when the tree contains an entrypoint that the manifest does not
classify. It also fails when a `pending` or classified row names a file that does
not exist in the tree or that discovery does not treat as an entrypoint; only a
`coveredBy` row may point at a non-entrypoint file, because it documents a helper
executed inside another row. Unknown or reused runner ids fail as well.

## Self-tests

`make examples-local` runs `make examples-local-selftest` first. The self-tests
build throwaway repository trees and assert that validation fails when:

- a rogue `.ts` or `.py` file under `examples/` is unclassified, or a rogue
  `.sh` runner under `ts/examples/` is unclassified;
- a `pending` row names a file that does not exist, or one discovery does not
  treat as an entrypoint;
- a classified `L3` or `I` row omits its named gap, or a declared gap is empty.

They also pin the documented exclusions against the real tree, so `bin/app.ts`
stays visible while `lib/`, `test/` and generated output stay out. The summary
tests assert that every manifest gap is printed and that a gap never changes a
row's result. The real-delivery validators are tested from both sides: a
record with a fabricated event id or a mismatched stream ARN fails, and a
missing notification (no SQS message id or no dropped `s3:TestEvent` id) fails.
A row that loses its real backend therefore cannot pass by regenerating a
payload.

The profile itself is tested the same way: a tag-only image, a fixed host port,
a fixed `container_name`, a fixed compose project name, a missing logical
endpoint, or an endpoint that omits its `AWS_ENDPOINT_URL_<SERVICE>` override
all fail validation. The Lambda runtime pins are covered from both ends: a
tag-only or missing `profile.lambda.images` entry fails validation, the runtime
refuses an unpinned reference, the runtime module may not name an image literal,
and the documented table must match the manifest's pins and dates.
`ConcurrencyIsolationTests` starts two real profiles at
once and asserts that the second run neither recreates nor removes the first
run's container, that the endpoints differ, and that the first database still
answers after the second stack is torn down. That test needs Docker and fails
with a clear message when Docker is unavailable, because a skipped concurrency
proof would not prove isolation. Run the suite alone with
`make examples-local-selftest`.

## Classes

Every manifest entry declares exactly one of:

| Value | Meaning |
| --- | --- |
| `L1` | Fully local: real application and framework code on local backends, assertions pass, no cloud gap. |
| `L2` | Local with an AWS-API emulator; the emulator's fidelity limits are documented. |
| `L3` | Every locally executable part runs for real, plus a named cloud gap that is never faked. |
| `I` | Infrastructure-only: synthesis plus construct assertions. |
| `pending: <milestone>` | Not wired yet (used when a future milestone owns the row). Reported as `PENDING-MILESTONE`, never counted as pass. |

`make examples-local` prints each row's class and, directly beneath the row, the
manifest `gap` when it has one, so the fidelity limit is visible next to the
result.

A skip is a failure. Go tests are run through `go test -json`, and any `skip`
event fails the row; example runners treat a non-zero exit, a timeout, or a
missing expected output as a failure.

## Manifest format

```json
{
  "version": 1,
  "profile": {
    "name": "tabletheory-examples-local",
    "composeFile": "scripts/local/docker-compose.yml",
    "containers": {
      "dynamodb-local": {
        "image": "amazon/dynamodb-local@sha256:...",
        "containerPort": 8000
      },
      "moto": {
        "image": "motoserver/moto@sha256:...",
        "containerPort": 5000
      }
    },
    "endpoints": {
      "dynamodb": {
        "container": "dynamodb-local",
        "env": ["AWS_ENDPOINT_URL", "AWS_ENDPOINT_URL_DYNAMODB", "DYNAMODB_ENDPOINT"]
      },
      "kms": {
        "container": "moto",
        "env": ["AWS_ENDPOINT_URL_KMS", "KMS_ENDPOINT"]
      }
    },
    "lambda": {
      "images": {
        "go": {
          "tag": "public.ecr.aws/lambda/provided:al2023",
          "digest": "sha256:...",
          "pinned": "2026-11-01"
        }
      }
    }
  },
  "entrypoints": {
    "examples/local-quickstart/main.go": {
      "run": "go-local-quickstart",
      "class": "L1",
      "description": "Go CRUD quickstart on DynamoDB Local."
    },
    "examples/cdk-multilang/local/go/writer.go": {
      "coveredBy": "examples/cdk-multilang/local/run-local.sh",
      "class": "L2",
      "gap": "KMS is emulated (no HSM, key policies or grants).",
      "description": "Executed inside run-local.sh."
    },
    "examples/encryption/main.go": {
      "run": "go-encryption",
      "class": "L2",
      "gap": "KMS is emulated (no HSM, key policies or grants); the envelope cryptography and KMS GenerateDataKey/Decrypt calls are real.",
      "description": "KMS envelope round-trip on DynamoDB Local."
    }
  },
  "suites": {
    "examples/multi-tenant": {
      "run": "multi-tenant-module-tests",
      "class": "L1",
      "description": "The example's separate Go module."
    }
  }
}
```

- `containers` declares every compose service with its digest-pinned image and
  container port; `endpoints` maps each logical service (`dynamodb`, `kms`,
  `sts`, `s3`, `sqs`; the example above abbreviates the last three) to a
  container and the environment variables that must point at it. `lambda.images`
  declares the three runtime images (`go`, `node`, `python`; one shown) as a
  `tag`, a multi-arch `digest` and the `pinned` date; the runtime composes
  `tag@digest`, so a moving tag cannot change what runs.
- Validation checks that every container image is digest-pinned, that the
  compose file declares the same image and publishes an ephemeral loopback port
  (`127.0.0.1::<containerPort>`), that no `container_name` or top-level compose
  `name` fixes an identity, that all five logical services exist, and that each
  one exposes its `AWS_ENDPOINT_URL_<SERVICE>` override. It also checks that all
  three Lambda runtime pins exist, carry a digest, a tagged image reference and
  an ISO pin date.
- `run` names a runner implemented in `scripts/local/run_examples_local.py`.
  Each runner is used by exactly one entry.
- `gap` is the named cloud or emulator-fidelity limit printed beneath the row
  in the summary. Every `L3` and `I` row must carry one; an `L2` row carries one
  when the emulator has a documented fidelity limit. Validation rejects an empty
  or non-string gap, and the field never changes a row's result.
- `coveredBy` points at another executed entry; the covered row inherits its
  result and is not run a second time. It is how a helper entrypoint
  (`local/go/writer.go`, `local/read.mts`, `local/read.py` — the halves of the
  cross-language check) stays visible without duplicating work.
- `pending` names a milestone, not a runner. A pending row still has to name a
  file that exists in the tree and that discovery treats as an entrypoint; it is
  printed on every run and never counted as pass.
- `suites` cover separate Go modules. A root `go test ./...` never reaches
  `examples/multi-tenant`, so its module test suite is a first-class row.

## Current coverage

The harness wires:

| Example | Class | How it is verified |
| --- | --- | --- |
| `examples/local-quickstart/main.go` | `L1` | `go run`; five print/CRUD outcome checks |
| `examples/cdk-multilang/local/run-local.sh` | `L2` | Real script; construct drift check plus a Go → TypeScript → Python round-trip whose `secret` field is encrypted on write and decrypted through the local KMS by all three runtimes. Gap: emulated KMS (no HSM, key policies or grants) |
| `examples/cdk-multilang/local/go/writer.go` | `L2` | `coveredBy` the `run-local.sh` row: writes the encrypted item and asserts it decrypts on read |
| `examples/cdk-multilang/local/read.mts` | `L2` | `coveredBy` the `run-local.sh` row: the Node reader validates the shape and decrypts the secret |
| `examples/cdk-multilang/local/read.py` | `L2` | `coveredBy` the `run-local.sh` row: the Python reader validates the shape and decrypts the secret |
| `examples/encryption/main.go` | `L2` | `go run` against DynamoDB Local and moto KMS: the plaintext field round-trips on read, and a raw `GetItem` proves the stored attribute is a v2 envelope (`edk`/`nonce`/`ct`) whose ciphertext does not contain the plaintext. Gap: emulated KMS (no HSM, key policies or grants) |
| `examples/multi-tenant/cmd/local/main.go` | `L1` | Real HTTP server; health, 401 refusals, signed-JWT signup, authenticated reads, cross-tenant 404 |
| `examples/multi-tenant/cmd/lambda/main.go` | `L1` | Route-matrix tests through API Gateway events and a loopback HTTP server |
| `examples/multi-tenant/cmd/token/main.go` | `L1` | Minted JWT claims plus refusal of incomplete arguments |
| `examples/multi-tenant` (module) | `L1` | `go test -json ./...` with skip detection; handler unit tests use the in-process fake, while the route-matrix and HTTP rows above cover the real-DynamoDB paths |
| `ts/examples/local.ts` | `L1` | `tsx` run; create/query/update/delete output checks |
| `py/examples/local_crud.py` | `L1` | `uv run`; put/get/`begins_with` output checks |
| `examples/basic/todo/main.go` | `L1` | The real CLI driven through `transcript.txt` on stdin; create/list/complete/delete output checks and a post-delete assertion |
| `examples/basic/notes/main.go` | `L1` | The real CLI driven through its transcript; CRUD plus the `gsi-user` and `gsi-category` reads, scoped so the personal note never appears in the work listing |
| `examples/basic/contacts/main.go` | `L1` | The real CLI driven through its transcript; CRUD plus `gsi-email`, `gsi-phone` and `gsi-name`, with a post-delete assertion |
| `examples/initialization/main.go` | `L3` | `-mode local` creates the table and performs a real write/read. The `aws`, `profile`, `minimal` and `debug` modes resolve real AWS defaults; they are the named cloud gap and never run here |
| `examples/typed-go/main.go` | `L1` | Creates the table, runs `typedFlow`, then reads back the updated name and asserts the `begins_with` result |
| `examples/drivers/main.go` | `L1` | Drives the loose `examples/*.go` snippets with seeded rows; asserts conditional-helper, transaction-builder, batch-get, list-operation, embedded-struct and FaceTheory TTL outcomes |
| `examples/feature_spotlight.go` | `L1` | `coveredBy` the driver row: insert-only create, optimistic update and guarded delete |
| `examples/list_operations_example.go` | `L1` | `coveredBy` the driver row: list append/prepend/element operations and a set DELETE |
| `examples/embedded_structs_example.go` | `L1` | `coveredBy` the driver row: single-table writes, `gsi1`/`gsi2` reads and the email/GSI2 update |
| `examples/facetheory_ttl_cache_example.go` | `L1` | `coveredBy` the driver row: real metadata write plus the freshness and TTL boundary helpers |
| `examples/release-state/main.go` | `L1` | Real `TransactWrite`: actual-state update, event append and conditional outbox create; read-back assertions plus refusal of a stale version |
| `ts/examples/release-state.ts` | `L1` | The same transition, read-backs and stale-version refusal through the TypeScript runtime; identical parity line |
| `py/examples/release_state.py` | `L1` | The same transition, read-backs and stale-version refusal through the Python runtime; identical parity line |
| `py/examples/gsi_query.py` | `L1` | Creates the table and index, writes two users and asserts the real GSI query returns only the matching email |
| `examples/optimization/main.go` | `L1` | Library demo: the query planner runs locally without DynamoDB; its real plan output is asserted |
| `examples/testing/user_service_test.go` | `L1` | `coveredBy` the optimization row: the mock-based unit-test suite runs with skip detection. These fakes are test doubles, never example verification |

The T2 rows above are all `L1` except `examples/initialization`, which is `L3`
because its AWS/profile/minimal/debug modes need a real AWS account and
credentials. The harness runs only the local mode, which performs a real
DynamoDB write and read.

The T3 rows (`examples/encryption` and the cdk-multilang local variant) are
`L2`: the envelope cryptography, KMS calls and cross-language decryption are
real, and the KMS emulator's limits are the named gap. The S3 and SQS emulators
are part of the profile and preflighted. The T4a payment reconcile row consumes
a real S3 notification through moto; the other S3 rows use s3proxy. Stream rows
consume real DynamoDB Local Streams, with the harness poll/invoke as the named
`L2` limit.

`optimization` and `testing` are intentionally library demos: the query planner
takes metadata/executor interfaces rather than a database, and `testing`
demonstrates mocks for unit tests. They run locally without DynamoDB, as scoped
by the local-execution need (Q3).

The T4b rows are covered by the blog and cdk-multilang tables above and are
shown in the generated summary like every other row. No TableTheory entrypoint
is left `pending`: discovery and classification are checked on every run, and an
unclassified entrypoint fails the run before any row executes.

The `examples/blog` module suite runs the module's own unit and template tests
(`go test -json ./...` with skip detection), including the table-name/template
alignment test. The root test targets exclude `examples/`, so this is the only
place those tests run.

## Adding an example

1. Add a runner function to `scripts/local/run_examples_local.py` that executes
   the real example and asserts its real outcome. Do not assert on mocks.
2. Register the runner in `RUNNERS`.
3. Add the entrypoint to `scripts/local/examples-local.json` with `class` and
   `run`. An `L3` or `I` row also needs its named `gap`; an `L2` row needs one
   when the emulator has a fidelity limit. If the example belongs to a later
   milestone, use `pending` instead.
4. Run `make examples-local` twice in a row. The second run must pass against a
   fresh database without manual cleanup.

## CI

`make examples-local` is the `examples-local` evidence gate. It runs on the
production host as part of the local record
(`scripts/evidence/collect.sh --gate examples-local`), and CI verifies the
recorded result on the pull request to `staging` without executing the harness.
The harness starts the whole profile itself with a project name and ephemeral
ports unique to the run, and removes it afterwards. It sets no AWS secrets and
no endpoint variables, because the harness owns that environment.

## Known gaps

- `CreateTable` is not idempotent for a model with a TTL field: when the table
  already exists with TTL enabled, AWS returns `ValidationException:
  TimeToLive is already enabled` from the TTL sync inside `CreateTable`. The
  multi-tenant example therefore provisions tables with `EnsureTable` (create if
  missing) and treats `ResourceInUseException` as typed success. A library-level
  fix is tracked separately.
- DynamoDB Local implements Streams. The T4a Python stream handler and the
  cdk-multilang archive handler are `L2`: their records are read from the real
  stream. The remaining fidelity limit is delivery - the harness, not a Lambda
  event source mapping, polls the stream and invokes the handler. DynamoDB Local
  does not run the TTL sweeper, so the archive row performs the delete itself
  and adds the documented TTL service identity to the real `REMOVE` record;
  stream ARNs carry the `ddblocal` region. See "DynamoDB Streams and S3
  notifications" above.
- The deployed cdk-multilang smoke is `L3` as a deployed-stack subject
  (docs/125). `scripts/smoke-local.sh` drives the same journeys against the
  locally run handlers, and the row drives the archive handler with a real
  DynamoDB stream `REMOVE` record. The surviving local limit is Function URL
  IAM policy authentication (docs/125: IAM policy evaluation).
- S3 notifications are real for the reconcile row: moto S3 delivers
  `ObjectCreated:Put` to moto SQS after the fixture drops the `s3:TestEvent`;
  the harness polls the queue and invokes the handler, which is the row's `L2`
  limit. moto omits the optional `sequencer`, `userIdentity`,
  `requestParameters` and `responseElements` record fields. SQS polling is real
  against ElasticMQ, but no TableTheory row consumes an SQS event source
  mapping, so managed SQS mapping delivery is not claimed. EventBridge has no
  TableTheory row.
- moto's STS accepts any role ARN and does not evaluate trust or IAM policies;
  the T4a partner-AssumeRole row treats the authorization decision as a named
  gap even though the `AssumeRole` call itself is real.
- The emulator images are digest-pinned but the s3proxy image publishes no
  semantic tag (the current pin came from `master`/commit `c7d5140`); refreshing
  it means re-running the S3 trial and updating both the compose file and this
  document.
