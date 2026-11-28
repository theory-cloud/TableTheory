import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import test from 'node:test';

import type { AttributeValue } from '@aws-sdk/client-dynamodb';
import { parse } from 'yaml';

import { TheorydbClient } from '../../src/client.js';
import { defineModel } from '../../src/model.js';
import { createStatefulDynamoDBClient } from '../../src/testkit/index.js';

// The shared managed-timestamp table the Go, TypeScript and Python suites all
// consume. It is resolved from this file's own URL so the path holds however the
// suite is launched.
const LIFECYCLE_TIMESTAMPS_PATH = new URL(
  '../../../contract-tests/serialization/lifecycle-timestamps.yml',
  import.meta.url,
);

type LifecycleTimestampsTable = {
  version: number;
  name: string;
  runtimes: string[];
  stamps: Record<string, string>;
  expectations: string[];
  facts: Record<string, Record<string, string>>;
};

function loadLifecycleTimestamps(): LifecycleTimestampsTable {
  assert.ok(
    existsSync(LIFECYCLE_TIMESTAMPS_PATH),
    `the shared managed-timestamp table must exist at ${LIFECYCLE_TIMESTAMPS_PATH.pathname}`,
  );
  const table = parse(
    readFileSync(LIFECYCLE_TIMESTAMPS_PATH, 'utf8'),
  ) as LifecycleTimestampsTable;
  assert.equal(table.version, 1);
  assert.ok(Object.keys(table.facts).length > 0);
  return table;
}

// A model that opts in with the explicit roles. Nothing here is inferred from an
// attribute name.
const ManagedTimestamps = defineModel({
  name: 'ManagedTimestamps',
  table: { name: 'lifecycle_timestamps' },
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
    { attribute: 'version', type: 'N', roles: ['version'] },
  ],
});

// A model that owns a column *named* like a managed timestamp and is
// deliberately not opted in. The runtime must never invent a value for it.
const OwnedCreatedAt = defineModel({
  name: 'OwnedCreatedAt',
  table: { name: 'lifecycle_timestamps_owned' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'createdAt', type: 'S', optional: true },
  ],
});

// One clock instance hands out the fixture stamps in order, one read per write,
// so the suite can tell a preserved creation time from a restamped one.
function scenarioClock(stamps: Record<string, string>): () => string {
  const sequence = [
    stamps.advancing_first,
    stamps.advancing_second,
    stamps.advancing_third,
  ];
  let calls = 0;
  return () => {
    const value = sequence[Math.min(calls, sequence.length - 1)];
    calls += 1;
    assert.ok(value !== undefined, 'the fixture must declare every stamp');
    return value;
  };
}

function requireOne(
  items: readonly Record<string, AttributeValue>[],
): Record<string, AttributeValue> {
  const [first] = items;
  assert.ok(first !== undefined, 'the fake must have stored an item');
  assert.equal(items.length, 1, 'the fake must have stored exactly one item');
  return first;
}

function timestampToken(
  value: AttributeValue | undefined,
  previous: string | undefined,
  stamps: Record<string, string>,
): string {
  if (value === undefined || !('S' in value)) return 'absent';
  const text = value.S ?? '';
  if (text === stamps.advancing_first) return 'stamp_first';
  if (text === stamps.advancing_second) return 'stamp_second';
  if (text === stamps.caller_supplied) return 'caller_supplied';
  if (previous !== undefined && text !== previous) return 'moved_on';
  return 'unrecognised';
}

function want(table: LifecycleTimestampsTable, fact: string): string {
  const column = table.facts[fact];
  assert.ok(column !== undefined, `the shared table must declare fact ${fact}`);
  const value = column.ts;
  assert.ok(value !== undefined, `fact ${fact} declares no ts expectation`);
  return value;
}

void test('shared managed-timestamp table: TypeScript column', async () => {
  const table = loadLifecycleTimestamps();
  assert.ok(table.runtimes.includes('ts'));
  for (const expectation of [
    'stamp_first',
    'stamp_second',
    'caller_supplied',
    'moved_on',
  ]) {
    assert.ok(
      table.expectations.includes(expectation),
      `the shared table must declare expectation ${expectation}`,
    );
  }

  const key = { PK: 'TIMESTAMP#1', SK: 'STATE' };
  const { client, fake } = createStatefulDynamoDBClient();
  const theorydb = new TheorydbClient(client, {
    now: scenarioClock(table.stamps),
  }).register(ManagedTimestamps, OwnedCreatedAt);

  // The first write of a fresh item is its creation: both managed attributes
  // come from the one clock read this write makes.
  await theorydb.save('ManagedTimestamps', { ...key, nickname: 'v0' });
  const stored = () => requireOne(fake.items('lifecycle_timestamps'));
  assert.equal(
    timestampToken(stored().createdAt, undefined, table.stamps),
    want(table, 'created_at_after_first_put'),
    'createdAt stored by the creating write',
  );
  assert.equal(
    timestampToken(stored().updatedAt, undefined, table.stamps),
    want(table, 'updated_at_after_first_put'),
    'updatedAt stored by the creating write',
  );

  // Read the item back — this is the value a caller holds before writing again.
  const loaded = (await theorydb.get('ManagedTimestamps', key)) as Record<
    string,
    unknown
  >;
  assert.ok(
    typeof loaded.createdAt === 'string' && loaded.createdAt !== '',
    'the read must return the stored creation time',
  );

  // The second write carries that creation time. It must survive.
  await theorydb.save('ManagedTimestamps', { ...loaded, nickname: 'v1' });
  assert.equal(
    timestampToken(stored().createdAt, undefined, table.stamps),
    want(table, 'created_at_after_second_put'),
    'createdAt after the second write must still be the creation time',
  );
  assert.equal(
    timestampToken(stored().updatedAt, undefined, table.stamps),
    want(table, 'updated_at_after_second_put'),
    'updatedAt must advance on the second write',
  );

  // An update advances the update time and leaves the creation time alone.
  const beforeUpdate = stored().updatedAt;
  await theorydb.update('ManagedTimestamps', { ...loaded, nickname: 'v2' }, [
    'nickname',
  ]);
  assert.equal(
    timestampToken(stored().createdAt, undefined, table.stamps),
    want(table, 'created_at_after_update'),
    'the update must not touch createdAt',
  );
  assert.equal(
    timestampToken(
      stored().updatedAt,
      beforeUpdate !== undefined && 'S' in beforeUpdate
        ? (beforeUpdate.S ?? undefined)
        : undefined,
      table.stamps,
    ),
    want(table, 'updated_at_after_update'),
    'the update must advance updatedAt',
  );

  // A column that was not opted in belongs to the model.
  await theorydb.save('OwnedCreatedAt', {
    PK: 'TIMESTAMP#2',
    SK: 'STATE',
    createdAt: table.stamps.caller_supplied,
  });
  assert.equal(
    timestampToken(
      requireOne(fake.items('lifecycle_timestamps_owned')).createdAt,
      undefined,
      table.stamps,
    ),
    want(table, 'not_opted_in_created_at_after_put'),
    'a column that was not opted in must store exactly what the model holds',
  );

  const owned = (await theorydb.get('OwnedCreatedAt', {
    PK: 'TIMESTAMP#2',
    SK: 'STATE',
  })) as Record<string, unknown>;
  assert.equal(
    owned.createdAt,
    table.stamps.caller_supplied,
    'the owning model reads its own value back unchanged',
  );
});

// The same opted-in shape on a table of its own, so the same-value journey
// below observes exactly one stored item.
const ManagedTimestampsRepeated = defineModel({
  name: 'ManagedTimestampsRepeated',
  table: { name: 'lifecycle_timestamps_repeated' },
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
    { attribute: 'version', type: 'N', roles: ['version'] },
  ],
});

// The half of the contract the read-back round trip cannot see: the same model
// value written twice, with no read in between, and then updated. A runtime that
// restamps passes the read-back journey — the caller hands the stored creation
// time back — and fails this one.
void test('shared managed-timestamp table: TypeScript same-value column', async () => {
  const table = loadLifecycleTimestamps();

  const { client, fake } = createStatefulDynamoDBClient();
  const theorydb = new TheorydbClient(client, {
    now: scenarioClock(table.stamps),
  }).register(ManagedTimestampsRepeated);

  const value: Record<string, unknown> = {
    PK: 'TIMESTAMP#SAME',
    SK: 'STATE',
    nickname: 'v0',
    version: 0,
  };

  await theorydb.save('ManagedTimestampsRepeated', value);
  assert.equal(
    timestampToken(
      requireOne(fake.items('lifecycle_timestamps_repeated')).createdAt,
      undefined,
      table.stamps,
    ),
    want(table, 'created_at_after_same_value_second_put'),
    'the creating write must store the creation time',
  );

  // Reuse the value: no read, no re-supplied creation time.
  value.nickname = 'v1';
  await theorydb.save('ManagedTimestampsRepeated', value);
  assert.equal(
    timestampToken(
      requireOne(fake.items('lifecycle_timestamps_repeated')).createdAt,
      undefined,
      table.stamps,
    ),
    want(table, 'created_at_after_same_value_second_put'),
    'writing the same value twice must keep the creation time',
  );
  assert.equal(
    timestampToken(
      requireOne(fake.items('lifecycle_timestamps_repeated')).updatedAt,
      undefined,
      table.stamps,
    ),
    want(table, 'updated_at_after_same_value_second_put'),
    'updatedAt must advance on the second write of the same value',
  );

  // The update that follows leaves the creation time alone.
  value.nickname = 'v2';
  await theorydb.update('ManagedTimestampsRepeated', value, ['nickname']);
  assert.equal(
    timestampToken(
      requireOne(fake.items('lifecycle_timestamps_repeated')).createdAt,
      undefined,
      table.stamps,
    ),
    want(table, 'created_at_after_same_value_update'),
    'the update must not touch createdAt',
  );
  assert.equal(
    timestampToken(
      requireOne(fake.items('lifecycle_timestamps_repeated')).updatedAt,
      table.stamps.advancing_second,
      table.stamps,
    ),
    want(table, 'updated_at_after_update'),
    'the update must advance updatedAt',
  );
});
