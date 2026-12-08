import assert from 'node:assert/strict';
import { test } from 'node:test';

import {
  CreateTableCommand,
  type DynamoDBClient,
} from '@aws-sdk/client-dynamodb';

import {
  createIsrCreationStore,
  decideIsrCreation,
  ISR_CREATION_REFUSAL_CODES,
  ISR_CREATION_SCHEMA_VERSION,
  ISR_CREATION_STATE_FRESH,
  ISR_CREATION_STATE_LEASED,
  isIsrEntryFresh,
  isrCreationBudgetKey,
  isrCreationEntryKey,
  isrCreationEntryView,
  isrCreationErrorCode,
  isrCreationSchemaSupported,
  isrCreationScopeCanonical,
  isrCreationScopeDigest,
  isrCreationVariantDigest,
  isReapableIsrEntry,
  isLostAttempt,
  IsrCreationError,
  type IsrCreationEntryRow,
  type IsrCreationScope,
  type IsrCreationStore,
} from '../../src/isr-creation.js';
import { TheorydbError } from '../../src/errors.js';
import { createStatefulDynamoDBClient } from '../../src/testkit/index.js';

const table = 'isr_creation_accounting_unit';
const scope: IsrCreationScope = {
  tenant: 'acme',
  route: '/products/{slug}',
  policy: 'isr-policy-v1',
};

type Harness = {
  ddb: DynamoDBClient;
  fake: ReturnType<typeof createStatefulDynamoDBClient>['fake'];
  store: IsrCreationStore;
  items: () => Array<Record<string, unknown>>;
  seed: (row: Record<string, { S?: string; N?: string }>) => void;
  clock: { now: number };
  advance: (seconds: number) => void;
  open: (capacityLimit: number) => IsrCreationStore;
};

async function harness(
  capacityLimit: number,
  overrides: {
    maxAttempts?: number;
    leaseDurationSeconds?: number;
  } = {},
): Promise<Harness> {
  const { client, fake } = createStatefulDynamoDBClient();
  const ddb = client as unknown as DynamoDBClient;
  const clock = { now: 1_000 };
  await client.send(
    new CreateTableCommand({
      TableName: table,
      KeySchema: [
        { AttributeName: 'pk', KeyType: 'HASH' },
        { AttributeName: 'sk', KeyType: 'RANGE' },
      ],
      AttributeDefinitions: [
        { AttributeName: 'pk', AttributeType: 'S' },
        { AttributeName: 'sk', AttributeType: 'S' },
      ],
      BillingMode: 'PAY_PER_REQUEST',
    }),
  );
  let sequence = 0;
  const open = (capacity: number): IsrCreationStore =>
    createIsrCreationStore({
      ddb,
      tableName: table,
      scope,
      capacityLimit: capacity,
      leaseDurationSeconds: overrides.leaseDurationSeconds ?? 30,
      ttlGraceSeconds: 3_600,
      maxAttempts: overrides.maxAttempts ?? 3,
      now: () => clock.now,
      token: () => {
        sequence += 1;
        return `token-${sequence}`;
      },
    });
  return {
    ddb,
    fake,
    store: open(capacityLimit),
    items: () => fake.items(table),
    seed: (row) => fake.seed(table, row as never),
    clock,
    advance: (seconds) => {
      clock.now += seconds;
    },
    open,
  };
}

function entryRow(
  overrides: Partial<IsrCreationEntryRow>,
): IsrCreationEntryRow {
  return {
    pk: 'pk',
    sk: 'sk',
    schemaVersion: ISR_CREATION_SCHEMA_VERSION,
    creationState: ISR_CREATION_STATE_LEASED,
    ...overrides,
  };
}

function budgetItem(h: Harness): Record<string, unknown> | undefined {
  return h
    .items()
    .find((item) => (item.sk as { S?: string } | undefined)?.S === 'BUDGET');
}

function activeEntries(h: Harness): number {
  const row = budgetItem(h);
  const value = row?.activeEntries as { N?: string } | undefined;
  return Number(value?.N ?? '0');
}

void test('key derivation is the shared contract', () => {
  assert.equal(
    isrCreationScopeCanonical(scope),
    'isr-creation-scope:v1\ntenant=acme\nroute=/products/{slug}\npolicy=isr-policy-v1\n',
  );
  assert.equal(
    isrCreationScopeDigest(scope),
    '39bd2d9b61cf7daf1d85b5599bf97a7decd032bb6fa52de81d7d464ed51a9564',
  );
  assert.deepEqual(isrCreationBudgetKey(scope), {
    pk: 'ISRCREATE#39bd2d9b61cf7daf1d85b5599bf97a7decd032bb6fa52de81d7d464ed51a9564',
    sk: 'BUDGET',
  });
  assert.equal(
    isrCreationVariantDigest('/products/red-shoes?color=red'),
    '4304f95873637eb70fb5d4835fd170f1f28f09d1357432ee8410f14216cf7fbb',
  );
});

void test('a forged identity is refused', () => {
  assert.throws(
    () =>
      isrCreationScopeCanonical({ tenant: 'a\nb', route: '/r', policy: 'p' }),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_invalid_request',
  );
  assert.throws(
    () => isrCreationVariantDigest(''),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_invalid_request',
  );
});

void test('decisions follow the contract order', () => {
  const request = {
    ownerId: 'worker-a',
    nowUnix: 2_000,
    leaseDurationSeconds: 30,
    capacityLimit: 3,
  };

  const fresh = decideIsrCreation(request, { budget: null, entry: null });
  assert.equal(fresh.kind, 'admit_new');
  assert.equal(fresh.createBudget, true);

  assert.equal(
    decideIsrCreation(request, {
      budget: {
        pk: 'p',
        sk: 's',
        schemaVersion: '1',
        capacityLimit: 3,
        activeEntries: 3,
      },
      entry: null,
    }).code,
    'isr_creation_capacity_exceeded',
  );
  assert.equal(
    decideIsrCreation(request, {
      budget: {
        pk: 'p',
        sk: 's',
        schemaVersion: '1',
        capacityLimit: 3,
        activeEntries: 1,
      },
      entry: entryRow({
        creationState: ISR_CREATION_STATE_FRESH,
        freshUntil: 2_100,
        htmlPointer: 's3://bucket/a.html',
      }),
    }).code,
    'isr_creation_already_fresh',
  );
  assert.equal(
    decideIsrCreation(request, {
      budget: {
        pk: 'p',
        sk: 's',
        schemaVersion: '1',
        capacityLimit: 3,
        activeEntries: 1,
      },
      entry: entryRow({ ownerId: 'worker-b', leaseExpiresAt: 2_100 }),
    }).code,
    'isr_creation_lease_held',
  );
  assert.equal(
    decideIsrCreation(request, {
      budget: {
        pk: 'p',
        sk: 's',
        schemaVersion: '1',
        capacityLimit: 3,
        activeEntries: 1,
      },
      entry: entryRow({
        ownerId: 'worker-a',
        leaseToken: 'token-a',
        leaseExpiresAt: 2_100,
      }),
    }).kind,
    'renew',
  );
  assert.throws(
    () =>
      decideIsrCreation(
        { ...request, capacityLimit: 9 },
        {
          budget: {
            pk: 'p',
            sk: 's',
            schemaVersion: '1',
            capacityLimit: 3,
            activeEntries: 0,
          },
          entry: null,
        },
      ),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_capacity_config_mismatch',
  );
});

void test('freshness and reapability are decided by the row boundary', () => {
  const fresh = isrCreationEntryView(
    entryRow({ creationState: ISR_CREATION_STATE_FRESH, freshUntil: 2_000 }),
  );
  assert.equal(isIsrEntryFresh(fresh, 1_999), true);
  assert.equal(isIsrEntryFresh(fresh, 2_000), false);
  assert.equal(isIsrEntryFresh(fresh, 2_001), false);
  assert.equal(fresh.leaseToken, '', 'a committed entry exposes no lease');

  assert.equal(
    isReapableIsrEntry(
      entryRow({ creationState: ISR_CREATION_STATE_FRESH, freshUntil: 2_000 }),
      2_000,
    ),
    true,
  );
  assert.equal(
    isReapableIsrEntry(
      entryRow({ creationState: ISR_CREATION_STATE_FRESH, freshUntil: 2_001 }),
      2_000,
    ),
    false,
  );
  assert.equal(
    isReapableIsrEntry(
      entryRow({
        creationState: ISR_CREATION_STATE_LEASED,
        leaseExpiresAt: 2_000,
      }),
      2_000,
    ),
    true,
  );
  assert.equal(
    isReapableIsrEntry(
      entryRow({
        creationState: ISR_CREATION_STATE_LEASED,
        leaseExpiresAt: 2_001,
      }),
      2_000,
    ),
    false,
  );
  assert.equal(
    isReapableIsrEntry(entryRow({ creationState: 'UNKNOWN' }), 2_000),
    false,
  );
  assert.equal(isReapableIsrEntry(null, 2_000), false);
  assert.deepEqual(isrCreationEntryView(null), {
    schemaVersion: '',
    creationState: '',
    ownerId: '',
    leaseToken: '',
    leaseExpiresAt: 0,
    generatedAt: 0,
    revalidateSeconds: 0,
    freshUntil: 0,
    htmlPointer: '',
    contentType: '',
    statusCode: 0,
    etag: '',
  });
});

void test('schema versions tolerate the legacy shape and fail closed on the unknown', () => {
  assert.equal(isrCreationSchemaSupported(undefined), true);
  assert.equal(isrCreationSchemaSupported(''), true);
  assert.equal(isrCreationSchemaSupported(ISR_CREATION_SCHEMA_VERSION), true);
  assert.equal(isrCreationSchemaSupported('2'), false);
  assert.equal(ISR_CREATION_REFUSAL_CODES.length, 9);
});

// repro_TT_ISR_CREATION/per_instance_cap_bypass: two independent stores over one
// table share one budget, so a third creation is refused even though each store
// would allow two.
void test('repro_TT_ISR_CREATION per_instance_cap_bypass', async () => {
  const h = await harness(2);
  const second = h.open(2);

  const first = await h.store.acquire({ cacheKey: '/a', ownerId: 'worker-a' });
  assert.equal(first.kind, 'admit_new');
  const secondResult = await second.acquire({
    cacheKey: '/b',
    ownerId: 'worker-b',
  });
  assert.equal(secondResult.kind, 'admit_new');

  await assert.rejects(
    () => second.acquire({ cacheKey: '/c', ownerId: 'worker-b' }),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_capacity_exceeded',
  );
  assert.equal(activeEntries(h), 2);
  assert.equal(
    h.items().length,
    3,
    'the budget plus exactly two counted entries',
  );
});

// repro_TT_ISR_CREATION/duplicate_acquire: a retried acquire renews the same lease
// and never consumes a second slot.
void test('repro_TT_ISR_CREATION duplicate_acquire renews in place', async () => {
  const h = await harness(2);
  const first = await h.store.acquire({ cacheKey: '/a', ownerId: 'worker-a' });
  assert.equal(first.kind, 'admit_new');
  assert.equal(first.activeEntries, 1);

  h.advance(10);
  const again = await h.store.acquire({ cacheKey: '/a', ownerId: 'worker-a' });
  assert.equal(again.kind, 'renew');
  assert.equal(again.leaseToken, first.leaseToken);
  assert.equal(again.activeEntries, 1);
  assert.ok(again.leaseExpiresAt > first.leaseExpiresAt);
  assert.equal(activeEntries(h), 1);
});

// repro_TT_ISR_CREATION/owner_mismatch: another owner can neither steal a live
// lease nor commit or release one it does not own.
void test('repro_TT_ISR_CREATION owner_mismatch', async () => {
  const h = await harness(2);
  const lease = await h.store.acquire({ cacheKey: '/a', ownerId: 'worker-a' });

  await assert.rejects(
    () => h.store.acquire({ cacheKey: '/a', ownerId: 'worker-b' }),
    (err: unknown) => isrCreationErrorCode(err) === 'isr_creation_lease_held',
  );
  await assert.rejects(
    () =>
      h.store.commit({
        cacheKey: '/a',
        ownerId: 'worker-b',
        leaseToken: lease.leaseToken,
        htmlPointer: 's3://bucket/a.html',
        generatedAtUnix: h.clock.now,
        revalidateSeconds: 60,
      }),
    (err: unknown) => isrCreationErrorCode(err) === 'isr_creation_not_owner',
  );
  await assert.rejects(
    () =>
      h.store.release({
        cacheKey: '/a',
        ownerId: 'worker-b',
        leaseToken: lease.leaseToken,
      }),
    (err: unknown) => isrCreationErrorCode(err) === 'isr_creation_not_owner',
  );
  assert.equal(activeEntries(h), 1);
});

// repro_TT_ISR_CREATION/missing_fresh_entry_refusal: a miss with the budget full
// is the typed capacity refusal and performs no write.
void test('repro_TT_ISR_CREATION missing_fresh_entry_refusal', async () => {
  const h = await harness(1);
  const lease = await h.store.acquire({ cacheKey: '/a', ownerId: 'worker-a' });
  await h.store.commit({
    cacheKey: '/a',
    ownerId: 'worker-a',
    leaseToken: lease.leaseToken,
    htmlPointer: 's3://bucket/a.html',
    generatedAtUnix: h.clock.now,
    revalidateSeconds: 60,
  });
  const before = h.items().length;

  await assert.rejects(
    () => h.store.acquire({ cacheKey: '/b', ownerId: 'worker-b' }),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_capacity_exceeded',
  );
  assert.equal(h.items().length, before, 'a capacity refusal writes nothing');
  assert.equal(activeEntries(h), 1);
});

// repro_TT_ISR_CREATION/fresh_shared_hit: a fresh entry is served through the
// refusal that carries it, with no lease and no write.
void test('repro_TT_ISR_CREATION fresh_shared_hit_writes_nothing', async () => {
  const h = await harness(2);
  const lease = await h.store.acquire({ cacheKey: '/a', ownerId: 'worker-a' });
  await h.store.commit({
    cacheKey: '/a',
    ownerId: 'worker-a',
    leaseToken: lease.leaseToken,
    htmlPointer: 's3://bucket/a.html',
    generatedAtUnix: h.clock.now,
    revalidateSeconds: 60,
    etag: '"etag-1"',
    contentType: 'text/html',
    statusCode: 200,
  });
  const before = h.items().length;

  await assert.rejects(
    () => h.store.acquire({ cacheKey: '/a', ownerId: 'worker-b' }),
    (err: unknown) => {
      assert.equal(isrCreationErrorCode(err), 'isr_creation_already_fresh');
      const fresh = (err as IsrCreationError).fresh;
      assert.equal(fresh?.htmlPointer, 's3://bucket/a.html');
      assert.equal(fresh?.etag, '"etag-1"');
      assert.equal(fresh?.leaseToken, '');
      return true;
    },
  );
  assert.equal(h.items().length, before, 'a shared hit writes nothing');

  const read = await h.store.get('/a');
  assert.equal(read.fresh, true);
  assert.equal(read.view?.htmlPointer, 's3://bucket/a.html');
});

// repro_TT_ISR_CREATION/duplicate_commit_release: retries never double count and
// never delete fresh content.
void test('repro_TT_ISR_CREATION duplicate_commit_and_release', async () => {
  const h = await harness(2);
  const lease = await h.store.acquire({ cacheKey: '/a', ownerId: 'worker-a' });
  const commit = {
    cacheKey: '/a',
    ownerId: 'worker-a',
    leaseToken: lease.leaseToken,
    htmlPointer: 's3://bucket/a.html',
    generatedAtUnix: h.clock.now,
    revalidateSeconds: 60,
  };
  await h.store.commit(commit);
  await h.store.commit(commit);
  assert.equal(activeEntries(h), 1);

  await h.store.release({
    cacheKey: '/a',
    ownerId: 'worker-a',
    leaseToken: lease.leaseToken,
  });
  assert.equal(activeEntries(h), 1, 'fresh content survives a release');
  assert.equal((await h.store.get('/a')).fresh, true);

  const abandoned = await h.store.acquire({
    cacheKey: '/b',
    ownerId: 'worker-a',
  });
  const release = {
    cacheKey: '/b',
    ownerId: 'worker-a',
    leaseToken: abandoned.leaseToken,
  };
  await h.store.release(release);
  await h.store.release(release);
  assert.equal(activeEntries(h), 1);
});

// repro_TT_ISR_CREATION/expiry: an expired lease is taken over and an expired
// entry is reaped, while fresh content is never deleted.
void test('repro_TT_ISR_CREATION expiry_and_reap', async () => {
  const h = await harness(2);
  const lease = await h.store.acquire({ cacheKey: '/a', ownerId: 'worker-a' });
  assert.deepEqual(await h.store.reapExpired(), { reaped: 0, skipped: 0 });

  h.clock.now = lease.leaseExpiresAt + 1;
  const takeover = await h.store.acquire({
    cacheKey: '/a',
    ownerId: 'worker-b',
  });
  assert.equal(takeover.kind, 'admit_takeover');
  assert.notEqual(takeover.leaseToken, lease.leaseToken);
  assert.equal(activeEntries(h), 1);

  await h.store.commit({
    cacheKey: '/a',
    ownerId: 'worker-b',
    leaseToken: takeover.leaseToken,
    htmlPointer: 's3://bucket/a.html',
    generatedAtUnix: h.clock.now,
    revalidateSeconds: 30,
  });
  assert.equal(
    (await h.store.reapExpired()).reaped,
    0,
    'fresh content is never reaped',
  );

  h.advance(31);
  assert.equal((await h.store.reapExpired()).reaped, 1);
  assert.equal(activeEntries(h), 0);
  const read = await h.store.get('/a');
  assert.equal(read.fresh, false);
  assert.equal(read.view, null);
});

// repro_TT_ISR_CREATION/migration: legacy rows keep working, unknown schemas fail
// closed, and the capacity converges only on an idle scope.
void test('repro_TT_ISR_CREATION migration', async () => {
  const h = await harness(2);
  const { pk } = isrCreationBudgetKey(scope);
  const key = isrCreationEntryKey(scope, '/legacy');
  h.seed({
    pk: { S: pk },
    sk: { S: 'BUDGET' },
    capacityLimit: { N: '2' },
    activeEntries: { N: '1' },
  });
  h.seed({
    pk: { S: key.pk },
    sk: { S: key.sk },
    creationState: { S: ISR_CREATION_STATE_FRESH },
    freshUntil: { N: '900' },
    generatedAt: { N: '800' },
    htmlPointer: { S: 's3://bucket/legacy.html' },
  });

  const legacy = await h.store.get('/legacy');
  assert.equal(legacy.fresh, false);
  assert.equal(legacy.view?.htmlPointer, 's3://bucket/legacy.html');

  const takeover = await h.store.acquire({
    cacheKey: '/legacy',
    ownerId: 'worker-a',
  });
  assert.equal(takeover.kind, 'admit_takeover');
  assert.equal(activeEntries(h), 1);

  // A different configured capacity refuses while entries are live.
  await assert.rejects(
    () => h.open(5).ensureScope(),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_capacity_config_mismatch',
  );

  // Once the scope is idle the capacity converges.
  await h.store.release({
    cacheKey: '/legacy',
    ownerId: 'worker-a',
    leaseToken: takeover.leaseToken,
  });
  await h.open(5).ensureScope();
  assert.equal(activeEntries(h), 0);
});

void test('an unknown schema version fails closed', async () => {
  const h = await harness(2);
  const { pk } = isrCreationBudgetKey(scope);
  h.seed({
    pk: { S: pk },
    sk: { S: 'BUDGET' },
    schemaVersion: { S: '77' },
    capacityLimit: { N: '2' },
    activeEntries: { N: '0' },
  });
  await assert.rejects(
    () => h.store.acquire({ cacheKey: '/a', ownerId: 'worker-a' }),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_schema_unsupported',
  );
});

void test('reap limit is bounded', async () => {
  const h = await harness(2);
  await assert.rejects(
    () => h.store.reapExpired(h.clock.now, 0),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_invalid_request',
  );
  await assert.rejects(
    () => h.store.reapExpired(h.clock.now, 1_000),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_invalid_request',
  );
});

void test('store configuration and inputs are validated', async () => {
  const h = await harness(2);
  for (const badCommit of [
    {
      cacheKey: '/a',
      ownerId: 'w',
      leaseToken: '',
      htmlPointer: 'p',
      generatedAtUnix: 1,
      revalidateSeconds: 1,
    },
    {
      cacheKey: '/a',
      ownerId: 'w',
      leaseToken: 't',
      htmlPointer: '',
      generatedAtUnix: 1,
      revalidateSeconds: 1,
    },
    {
      cacheKey: '/a',
      ownerId: 'w',
      leaseToken: 't',
      htmlPointer: 'p',
      generatedAtUnix: 0,
      revalidateSeconds: 1,
    },
    {
      cacheKey: '/a',
      ownerId: 'w',
      leaseToken: 't',
      htmlPointer: 'p',
      generatedAtUnix: 1,
      revalidateSeconds: 0,
    },
  ]) {
    await assert.rejects(
      () => h.store.commit(badCommit),
      (err: unknown) =>
        isrCreationErrorCode(err) === 'isr_creation_invalid_request',
    );
  }
  assert.throws(
    () =>
      createIsrCreationStore({
        ddb: h.ddb,
        tableName: '',
        scope,
        capacityLimit: 1,
      }),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_invalid_request',
  );
  assert.throws(
    () =>
      createIsrCreationStore({
        ddb: h.ddb,
        tableName: table,
        scope,
        capacityLimit: 0,
      }),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_invalid_request',
  );
  assert.throws(
    () =>
      createIsrCreationStore({
        ddb: h.ddb,
        tableName: table,
        scope: { tenant: '', route: '/r', policy: 'p' },
        capacityLimit: 1,
      }),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_invalid_request',
  );
  await assert.rejects(
    () => h.store.acquire({ cacheKey: '', ownerId: 'worker-a' }),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_invalid_request',
  );
  await assert.rejects(
    () => h.store.get(''),
    (err: unknown) =>
      isrCreationErrorCode(err) === 'isr_creation_invalid_request',
  );
});

void test('invalidate purges one counted entry and frees its slot', async () => {
  const h = await harness(2);
  await h.store.acquire({ cacheKey: '/a', ownerId: 'worker-a' });
  await h.store.invalidate('/a');
  assert.equal(activeEntries(h), 0);
  await h.store.invalidate('/a');
  assert.equal(activeEntries(h), 0);
});

void test('an unused scope reports no budget and no entry', async () => {
  const h = await harness(2);
  assert.equal(await h.store.budget(), null);
  const read = await h.store.get('/absent');
  assert.equal(read.view, null);
  assert.equal(read.fresh, false);
});

// repro_TT_ISR_CREATION/conflict_exhaustion: a sustained transaction conflict is
// re-read and re-classified, and its exhaustion is the typed contended refusal -
// not a leaked framework error.
void test('repro: a sustained conflict exhausts into the contended refusal', async () => {
  const h = await harness(3, { maxAttempts: 2 });
  h.fake.queueTransactionCancellation([
    { Code: 'TransactionConflict', Message: 'transaction conflict' },
  ]);

  await assert.rejects(
    () =>
      h.store.acquire({
        cacheKey: '/products/red?color=red',
        ownerId: 'worker-a',
      }),
    (err: unknown) => {
      assert.equal(
        isrCreationErrorCode(err),
        'isr_creation_contended',
        'a sustained conflict must surface as the typed contended refusal',
      );
      return true;
    },
  );
});

// repro_TT_ISR_CREATION/conflict_escalation_guard: a cancellation that does not
// mean contention propagates as itself, so a stuck service is never reported as
// a normal capacity refusal.
void test('repro: a non-conflict cancellation is not called contention', async () => {
  const h = await harness(3, { maxAttempts: 2 });
  h.fake.queueTransactionCancellation([
    { Code: 'ValidationError', Message: 'malformed update expression' },
  ]);

  await assert.rejects(
    () =>
      h.store.acquire({
        cacheKey: '/products/red?color=red',
        ownerId: 'worker-a',
      }),
    (err: unknown) => {
      assert.notEqual(
        isrCreationErrorCode(err),
        'isr_creation_contended',
        'a non-conflict cancellation must not be reported as contention',
      );
      assert.equal(
        (err as { code?: string }).code,
        'ErrTransactionFailed',
        'the service failure must propagate as the framework error',
      );
      return true;
    },
  );
});

// repro_TT_ISR_CREATION/typed_refusal_needs_no_write: an ordinary typed refusal
// is decided from the read, so a queued conflict can never re-classify it.
void test('repro: a capacity refusal needs no transaction', async () => {
  const h = await harness(1);
  await h.store.acquire({
    cacheKey: '/products/red?color=red',
    ownerId: 'worker-a',
  });
  h.fake.queueTransactionCancellation([
    { Code: 'TransactionConflict', Message: 'transaction conflict' },
  ]);
  const itemsBefore = h.items().length;

  await assert.rejects(
    () =>
      h.store.acquire({
        cacheKey: '/products/green?color=green',
        ownerId: 'worker-b',
      }),
    (err: unknown) => {
      assert.equal(
        isrCreationErrorCode(err),
        'isr_creation_capacity_exceeded',
        'the capacity refusal keeps its own identity',
      );
      return true;
    },
  );
  assert.equal(h.items().length, itemsBefore, 'a refusal writes nothing');
});

// repro_TT_ISR_CREATION/conflict_classification: the neutral classes map onto
// exactly the retry set and nothing else.
void test('repro: only a lost attempt is retried', () => {
  const classes: Record<string, { code: string }> = {
    condition_failed: { code: 'ErrConditionFailed' },
    transaction_conflict: { code: 'ErrTransactionConflict' },
    throttled: { code: 'ErrThrottled' },
    transaction_failed: { code: 'ErrTransactionFailed' },
    item_not_found: { code: 'ErrItemNotFound' },
    unknown_error: { code: 'ErrSomethingElse' },
  };
  const retry = new Set(['condition_failed', 'transaction_conflict']);
  for (const [name, err] of Object.entries(classes)) {
    assert.equal(
      isLostAttempt(new TheorydbError(err.code as never, name)),
      retry.has(name),
      `${name} classification`,
    );
  }
  assert.equal(isLostAttempt(new Error('transport closed')), false);
  assert.equal(isLostAttempt(null), false);
});
