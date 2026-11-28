import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import test from 'node:test';

import type { AttributeValue } from '@aws-sdk/client-dynamodb';
import { parse } from 'yaml';

import { TheorydbClient } from '../../src/client.js';
import { defineModel } from '../../src/model.js';
import { createStatefulDynamoDBClient } from '../../src/testkit/index.js';

// Managed created_at is set exactly once per item, on every TypeScript write
// path. The rule belongs to the write, not to the object the caller holds: a
// value that carries no creation time stores the one the item already stores, so
// a modified copy, a rebuild from a literal, a retried batch flush and a
// transactional put all keep it.
//
// Everything language-neutral about the rule lives in
// contract-tests/serialization/lifecycle-timestamps.yml; this file is the
// TypeScript journey over it.

const LIFECYCLE_TIMESTAMPS_PATH = new URL(
  '../../../contract-tests/serialization/lifecycle-timestamps.yml',
  import.meta.url,
);

type LifecycleTimestampsTable = {
  version: number;
  stamps: Record<string, string>;
  facts: Record<string, Record<string, string>>;
};

function loadLifecycleTimestamps(): LifecycleTimestampsTable {
  assert.ok(
    existsSync(LIFECYCLE_TIMESTAMPS_PATH),
    `the shared managed-timestamp table must exist at ${LIFECYCLE_TIMESTAMPS_PATH.pathname}`,
  );
  return parse(
    readFileSync(LIFECYCLE_TIMESTAMPS_PATH, 'utf8'),
  ) as LifecycleTimestampsTable;
}

const ManagedSetOnce = defineModel({
  name: 'ManagedSetOnce',
  table: { name: 'created_at_set_once' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'nickname', type: 'S', optional: true, omit_empty: true },
    { attribute: 'createdAt', type: 'S', roles: ['created_at'] },
    { attribute: 'updatedAt', type: 'S', roles: ['updated_at'] },
  ],
});

// An advancing clock that does not clamp, so an update time that never moved
// fails instead of passing because the sequence ran out.
function journeyClock(stamps: Record<string, string>): () => string {
  const sequence = [
    stamps.advancing_first,
    stamps.advancing_second,
    stamps.advancing_third,
    '2026-01-02T03:04:08.000000004Z',
    '2026-01-02T03:04:09.000000005Z',
    '2026-01-02T03:04:10.000000006Z',
  ];
  let calls = 0;
  return () => {
    const value = sequence[Math.min(calls, sequence.length - 1)];
    calls += 1;
    assert.ok(
      value !== undefined,
      'the clock sequence must declare every instant',
    );
    return value;
  };
}

function storedAt(
  items: readonly Record<string, AttributeValue>[],
  attribute: string,
): string {
  assert.equal(items.length, 1, 'the fake must have stored exactly one item');
  const item = items[0];
  assert.ok(item !== undefined, 'the fake must have stored an item');
  const value = item[attribute];
  assert.ok(value !== undefined && 'S' in value, `${attribute} must be stored`);
  return value.S ?? '';
}

// A value for the same item that carries no creation time, which is what a
// modified copy, a rebuild from a literal or a retried flush look like.
function uncreated(nickname: string): Record<string, unknown> {
  return { PK: 'SET#ONCE', SK: 'STATE', nickname };
}

function newClient(): {
  theorydb: TheorydbClient;
  fake: ReturnType<typeof createStatefulDynamoDBClient>['fake'];
  stamps: Record<string, string>;
} {
  const fixture = loadLifecycleTimestamps();
  const { client, fake } = createStatefulDynamoDBClient();
  const theorydb = new TheorydbClient(client, {
    now: journeyClock(fixture.stamps),
  }).register(ManagedSetOnce);
  return { theorydb, fake, stamps: fixture.stamps };
}

void test('created_at is set once across put, copy, batch and transaction', async () => {
  const { theorydb, fake } = newClient();
  const items = () => fake.items('created_at_set_once');

  await theorydb.save('ManagedSetOnce', uncreated('v0'));
  const createdAt = storedAt(items(), 'createdAt');
  let updatedAt = storedAt(items(), 'updatedAt');

  await theorydb.save('ManagedSetOnce', uncreated('v1'));
  assert.equal(
    storedAt(items(), 'createdAt'),
    createdAt,
    'a modified copy put',
  );
  assert.notEqual(
    storedAt(items(), 'updatedAt'),
    updatedAt,
    'a put advances the update time',
  );
  updatedAt = storedAt(items(), 'updatedAt');

  await theorydb.batchWrite('ManagedSetOnce', { puts: [uncreated('v2')] });
  assert.equal(storedAt(items(), 'createdAt'), createdAt, 'a batch put');
  assert.notEqual(
    storedAt(items(), 'updatedAt'),
    updatedAt,
    'a batch put advances the update time',
  );
  updatedAt = storedAt(items(), 'updatedAt');

  await theorydb.transactWrite([
    { kind: 'put', model: 'ManagedSetOnce', item: uncreated('v3') },
  ]);
  assert.equal(
    storedAt(items(), 'createdAt'),
    createdAt,
    'a transactional put',
  );
  assert.notEqual(
    storedAt(items(), 'updatedAt'),
    updatedAt,
    'a transactional put advances the update time',
  );
});

void test('the same held value replays through every put path', async () => {
  const { theorydb, fake } = newClient();
  const items = () => fake.items('created_at_set_once');

  const held = uncreated('held');
  await theorydb.create('ManagedSetOnce', held);
  const createdAt = storedAt(items(), 'createdAt');

  await theorydb.batchWrite('ManagedSetOnce', { puts: [held] });
  assert.equal(storedAt(items(), 'createdAt'), createdAt, 'batch write replay');

  await theorydb.batchWrite('ManagedSetOnce', { puts: [held] });
  assert.equal(
    storedAt(items(), 'createdAt'),
    createdAt,
    'second batch write replay',
  );

  await theorydb.transactWrite([
    { kind: 'put', model: 'ManagedSetOnce', item: held },
  ]);
  assert.equal(
    storedAt(items(), 'createdAt'),
    createdAt,
    'transactional put replay',
  );

  await theorydb.transactWrite([
    { kind: 'put', model: 'ManagedSetOnce', item: held },
  ]);
  assert.equal(
    storedAt(items(), 'createdAt'),
    createdAt,
    'second transactional put replay',
  );

  await theorydb.save('ManagedSetOnce', held);
  assert.equal(storedAt(items(), 'createdAt'), createdAt, 'single put replay');
});

void test('a value that supplies its own creation time is stored verbatim', async () => {
  const { theorydb, fake } = newClient();
  const supplied = '2020-05-06T07:08:09.101112131Z';

  await theorydb.save('ManagedSetOnce', {
    ...uncreated('v0'),
    createdAt: supplied,
  });
  assert.equal(
    storedAt(fake.items('created_at_set_once'), 'createdAt'),
    supplied,
  );
});

void test('the shared table pins the ts column for uncreated copies', async () => {
  const fixture = loadLifecycleTimestamps();
  const want = (fact: string): string => {
    const column = fixture.facts[fact];
    assert.ok(
      column !== undefined,
      `the shared table must declare fact ${fact}`,
    );
    const value = column.ts;
    assert.ok(value !== undefined, `fact ${fact} declares no ts expectation`);
    return value;
  };

  const { theorydb, fake, stamps } = newClient();
  const items = () => fake.items('created_at_set_once');

  await theorydb.save('ManagedSetOnce', uncreated('v0'));
  assert.equal(want('created_at_after_uncreated_copy_put'), 'stamp_first');
  assert.equal(storedAt(items(), 'createdAt'), stamps.advancing_first);

  await theorydb.save('ManagedSetOnce', uncreated('v1'));
  assert.equal(
    storedAt(items(), 'createdAt'),
    stamps.advancing_first,
    'a modified copy keeps the stored creation time',
  );
  assert.equal(want('created_at_after_uncreated_copy_put'), 'stamp_first');

  await theorydb.batchWrite('ManagedSetOnce', { puts: [uncreated('v2')] });
  assert.equal(
    storedAt(items(), 'createdAt'),
    stamps.advancing_first,
    'a batch put keeps the stored creation time',
  );
  assert.equal(
    want('created_at_after_uncreated_copy_batch_write'),
    'stamp_first',
  );

  await theorydb.transactWrite([
    { kind: 'put', model: 'ManagedSetOnce', item: uncreated('v3') },
  ]);
  assert.equal(
    storedAt(items(), 'createdAt'),
    stamps.advancing_first,
    'a transactional put keeps the stored creation time',
  );
  assert.equal(
    want('created_at_after_uncreated_copy_transactional_put'),
    'stamp_first',
  );
});
