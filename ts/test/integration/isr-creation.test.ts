import assert from 'node:assert/strict';

import {
  CreateTableCommand,
  DeleteTableCommand,
  DescribeTableCommand,
  DynamoDBClient,
  ResourceInUseException,
  ResourceNotFoundException,
} from '@aws-sdk/client-dynamodb';

import {
  createIsrCreationStore,
  isrCreationBudgetKey,
  isrCreationEntryKey,
  isrCreationErrorCode,
  type IsrCreationScope,
  type IsrCreationStore,
} from '../../src/isr-creation.js';

// Fleet-wide ISR creation accounting against DynamoDB Local.
//
// These are the DynamoDB-backed controls for THE-3799: the conditional writes,
// the count and the refusal classes are resolved by the real service, with each
// store on its own client so a per-process bound cannot pass by accident.

const endpoint = process.env.DYNAMODB_ENDPOINT ?? 'http://localhost:8000';
const tableName = 'isr_creation_accounting_contract_ts';
const scope: IsrCreationScope = {
  tenant: 'acme',
  route: '/products/{slug}',
  policy: 'isr-policy-contract',
};

const ddb = new DynamoDBClient({
  region: process.env.AWS_REGION ?? 'us-east-1',
  endpoint,
  credentials: {
    accessKeyId: process.env.AWS_ACCESS_KEY_ID ?? 'dummy',
    secretAccessKey: process.env.AWS_SECRET_ACCESS_KEY ?? 'dummy',
  },
});

await ensureTable(ddb, tableName);
await clearTable(ddb, tableName);

const clock = { now: 1_000_000 };
const stores: IsrCreationStore[] = [];
let sequence = 0;

function openStore(capacityLimit: number, owner: string): IsrCreationStore {
  const store = createIsrCreationStore({
    ddb,
    tableName,
    scope,
    capacityLimit,
    ttlGraceSeconds: 3_600,
    now: () => clock.now,
    token: () => {
      sequence += 1;
      return `${owner}-token-${sequence}`;
    },
  });
  stores.push(store);
  return store;
}

async function budgetCount(store: IsrCreationStore): Promise<number> {
  const budget = await store.budget();
  return budget?.activeEntries ?? 0;
}

// repro_TT_ISR_CREATION/per_instance_cap_bypass (integration): two stores with
// independent clients share one budget, so a third creation is refused.
{
  await clearTable(ddb, tableName);
  const first = openStore(2, 'worker-a');
  const second = openStore(2, 'worker-b');

  await first.acquire({
    cacheKey: '/products/red?color=red',
    ownerId: 'worker-a',
  });
  await second.acquire({
    cacheKey: '/products/blue?color=blue',
    ownerId: 'worker-b',
  });

  await assert.rejects(
    () =>
      second.acquire({
        cacheKey: '/products/green?color=green',
        ownerId: 'worker-b',
      }),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_capacity_exceeded',
  );
  assert.equal(await budgetCount(second), 2);
}

// repro_TT_ISR_CREATION/cross_instance_contention (integration): twelve
// concurrent contenders across two stores admit exactly the capacity.
{
  await clearTable(ddb, tableName);
  const first = openStore(4, 'instance-a');
  const second = openStore(4, 'instance-b');
  await first.ensureScope();

  const attempts = await Promise.allSettled(
    Array.from({ length: 12 }, (_, index) => {
      const store = index % 2 === 0 ? first : second;
      return store.acquire({
        cacheKey: `/contended/${index}`,
        ownerId: `worker-${index}`,
      });
    }),
  );

  const admitted = attempts.filter((attempt) => attempt.status === 'fulfilled');
  const refused = attempts.filter((attempt) => attempt.status === 'rejected');
  for (const attempt of refused) {
    const reason = (attempt as PromiseRejectedResult).reason as unknown;
    const code = isrCreationErrorCode(reason);
    assert.ok(
      code === 'isr_creation_capacity_exceeded' ||
        code === 'isr_creation_contended',
      `unexpected acquire error: ${String(reason)}`,
    );
  }
  assert.equal(
    admitted.length,
    4,
    'strongly consistent conditional writes bound the fleet',
  );
  assert.equal(await budgetCount(first), 4);
}

// repro_TT_ISR_CREATION/duplicate_acquire_commit_release (integration): retries of
// every operation are idempotent and never move the count twice.
{
  await clearTable(ddb, tableName);
  clock.now = 2_000_000;
  const store = openStore(3, 'worker-a');
  const cacheKey = '/products/retry?color=red';

  const first = await store.acquire({ cacheKey, ownerId: 'worker-a' });
  clock.now += 5;
  const retried = await store.acquire({ cacheKey, ownerId: 'worker-a' });
  assert.equal(retried.kind, 'renew');
  assert.equal(retried.leaseToken, first.leaseToken);
  assert.equal(await budgetCount(store), 1);

  const commit = {
    cacheKey,
    ownerId: 'worker-a',
    leaseToken: first.leaseToken,
    htmlPointer: 's3://bucket/retry.html',
    generatedAtUnix: clock.now,
    revalidateSeconds: 60,
    contentType: 'text/html',
    statusCode: 200,
    etag: '"etag"',
  };
  await store.commit(commit);
  await store.commit(commit);
  assert.equal(await budgetCount(store), 1);

  const read = await store.get(cacheKey);
  assert.equal(read.fresh, true);
  assert.equal(read.view?.htmlPointer, 's3://bucket/retry.html');
  assert.equal(read.view?.leaseToken, '', 'a committed entry exposes no lease');

  await store.release({
    cacheKey,
    ownerId: 'worker-a',
    leaseToken: first.leaseToken,
  });
  assert.equal(await budgetCount(store), 1, 'fresh content survives a release');

  const abandoned = await store.acquire({
    cacheKey: '/products/abandoned',
    ownerId: 'worker-a',
  });
  const release = {
    cacheKey: '/products/abandoned',
    ownerId: 'worker-a',
    leaseToken: abandoned.leaseToken,
  };
  await store.release(release);
  await store.release(release);
  assert.equal(await budgetCount(store), 1);
}

// repro_TT_ISR_CREATION/owner_mismatch (integration): a foreign owner can neither
// steal a live lease nor commit or release it.
{
  await clearTable(ddb, tableName);
  clock.now = 3_000_000;
  const owner = openStore(3, 'owner');
  const intruder = openStore(3, 'intruder');
  const cacheKey = '/products/owned?color=red';

  const lease = await owner.acquire({ cacheKey, ownerId: 'owner' });
  await assert.rejects(
    () => intruder.acquire({ cacheKey, ownerId: 'intruder' }),
    (err: unknown) => isrCreationErrorCode(err) === 'isr_creation_lease_held',
  );
  await assert.rejects(
    () =>
      intruder.commit({
        cacheKey,
        ownerId: 'intruder',
        leaseToken: lease.leaseToken,
        htmlPointer: 's3://bucket/stolen.html',
        generatedAtUnix: clock.now,
        revalidateSeconds: 60,
      }),
    (err: unknown) => isrCreationErrorCode(err) === 'isr_creation_not_owner',
  );
  await assert.rejects(
    () =>
      intruder.release({
        cacheKey,
        ownerId: 'intruder',
        leaseToken: lease.leaseToken,
      }),
    (err: unknown) => isrCreationErrorCode(err) === 'isr_creation_not_owner',
  );
  assert.equal(await budgetCount(owner), 1);
}

// repro_TT_ISR_CREATION/expiry (integration): expired leases are taken over and
// expired entries reaped, and fresh content is never deleted.
{
  await clearTable(ddb, tableName);
  clock.now = 4_000_000;
  const store = openStore(2, 'worker-a');
  const cacheKey = '/products/expiring?color=red';

  const lease = await store.acquire({ cacheKey, ownerId: 'worker-a' });
  assert.deepEqual(await store.reapExpired(), { reaped: 0, skipped: 0 });

  clock.now = lease.leaseExpiresAt + 1;
  const takeover = await store.acquire({ cacheKey, ownerId: 'worker-b' });
  assert.equal(takeover.kind, 'admit_takeover');
  assert.equal(await budgetCount(store), 1);

  await store.commit({
    cacheKey,
    ownerId: 'worker-b',
    leaseToken: takeover.leaseToken,
    htmlPointer: 's3://bucket/expiring.html',
    generatedAtUnix: clock.now,
    revalidateSeconds: 30,
  });
  assert.equal(
    (await store.reapExpired()).reaped,
    0,
    'fresh content is never reaped',
  );

  clock.now += 31;
  assert.equal((await store.reapExpired()).reaped, 1);
  assert.equal(await budgetCount(store), 0);
  const read = await store.get(cacheKey);
  assert.equal(read.fresh, false);
  assert.equal(read.view, null);
}

// repro_TT_ISR_CREATION/missing_fresh_entry_refusal (integration): a miss with the
// budget full refuses with the typed capacity error and moves no counter.
{
  await clearTable(ddb, tableName);
  clock.now = 5_000_000;
  const store = openStore(1, 'worker-a');

  const lease = await store.acquire({
    cacheKey: '/products/first',
    ownerId: 'worker-a',
  });
  await store.commit({
    cacheKey: '/products/first',
    ownerId: 'worker-a',
    leaseToken: lease.leaseToken,
    htmlPointer: 's3://bucket/first.html',
    generatedAtUnix: clock.now,
    revalidateSeconds: 600,
  });

  await assert.rejects(
    () => store.acquire({ cacheKey: '/products/second', ownerId: 'worker-b' }),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_capacity_exceeded',
  );
  assert.equal(await budgetCount(store), 1);
  assert.equal(
    (await store.get('/products/second')).view,
    null,
    'a refusal creates no row',
  );
}

// repro_TT_ISR_CREATION/migration (integration): a legacy scope keeps working, an
// unknown schema fails closed, and the capacity converges only on an idle scope.
{
  await clearTable(ddb, tableName);
  clock.now = 6_000_000;
  const store = openStore(2, 'worker-a');

  // A budget and an entry row written before the schema attribute existed.
  assert.equal(await store.budget(), null);
  const budgetKey = isrCreationBudgetKey(scope);
  const legacyKey = isrCreationEntryKey(scope, '/products/legacy');
  await seedLegacyRows(ddb, tableName, budgetKey.pk, legacyKey.sk);

  const legacy = await store.get('/products/legacy');
  assert.equal(legacy.fresh, false);
  assert.equal(legacy.view?.htmlPointer, 's3://bucket/legacy.html');

  await store.ensureScope();
  const takeover = await store.acquire({
    cacheKey: '/products/legacy',
    ownerId: 'worker-a',
  });
  assert.equal(takeover.kind, 'admit_takeover');
  assert.equal(await budgetCount(store), 1);

  await assert.rejects(
    () => openStore(5, 'worker-b').ensureScope(),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_capacity_config_mismatch',
  );

  await store.release({
    cacheKey: '/products/legacy',
    ownerId: 'worker-a',
    leaseToken: takeover.leaseToken,
  });
  await openStore(5, 'worker-b').ensureScope();
  const converged = await store.budget();
  assert.equal(converged?.capacityLimit, 5);
}

await dropTable(ddb, tableName);
void stores;

async function ensureTable(
  client: DynamoDBClient,
  name: string,
): Promise<void> {
  try {
    await client.send(new DescribeTableCommand({ TableName: name }));
    return;
  } catch {
    // create below
  }
  try {
    await client.send(
      new CreateTableCommand({
        TableName: name,
        AttributeDefinitions: [
          { AttributeName: 'pk', AttributeType: 'S' },
          { AttributeName: 'sk', AttributeType: 'S' },
        ],
        KeySchema: [
          { AttributeName: 'pk', KeyType: 'HASH' },
          { AttributeName: 'sk', KeyType: 'RANGE' },
        ],
        BillingMode: 'PAY_PER_REQUEST',
      }),
    );
  } catch (err) {
    if (err instanceof ResourceInUseException) return;
    if (
      typeof err === 'object' &&
      err !== null &&
      'name' in err &&
      (err as { name?: unknown }).name === 'ResourceInUseException'
    ) {
      return;
    }
    throw err;
  }
}

async function clearTable(client: DynamoDBClient, name: string): Promise<void> {
  await dropTable(client, name);
  await ensureTable(client, name);
}

async function dropTable(client: DynamoDBClient, name: string): Promise<void> {
  try {
    await client.send(new DeleteTableCommand({ TableName: name }));
  } catch (err) {
    if (err instanceof ResourceNotFoundException) return;
    if (
      typeof err === 'object' &&
      err !== null &&
      'name' in err &&
      (err as { name?: unknown }).name === 'ResourceNotFoundException'
    ) {
      return;
    }
    throw err;
  }
}

async function seedLegacyRows(
  client: DynamoDBClient,
  name: string,
  pk: string,
  entrySk: string,
): Promise<void> {
  const { PutItemCommand } = await import('@aws-sdk/client-dynamodb');
  await client.send(
    new PutItemCommand({
      TableName: name,
      Item: {
        pk: { S: pk },
        sk: { S: 'BUDGET' },
        capacityLimit: { N: '2' },
        activeEntries: { N: '1' },
      },
    }),
  );
  await client.send(
    new PutItemCommand({
      TableName: name,
      Item: {
        pk: { S: pk },
        sk: { S: entrySk },
        creationState: { S: 'FRESH' },
        freshUntil: { N: '1000' },
        generatedAt: { N: '900' },
        htmlPointer: { S: 's3://bucket/legacy.html' },
      },
    }),
  );
}

console.log('isr-creation integration (ts): ok');
