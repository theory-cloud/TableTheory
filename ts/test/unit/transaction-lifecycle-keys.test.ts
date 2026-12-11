import assert from 'node:assert/strict';
import test from 'node:test';

import {
  BatchGetItemCommand,
  GetItemCommand,
  PutItemCommand,
  TransactWriteItemsCommand,
  type AttributeValue,
  type DynamoDBClient,
} from '@aws-sdk/client-dynamodb';

import { TheorydbClient } from '../../src/client.js';
import { defineModel } from '../../src/model.js';
import {
  createStatefulDynamoDBClient,
  type StatefulDynamoDBFake,
} from '../../src/testkit/index.js';

// Which key a creation-time read answers for, and how many times it asks.
//
// A transactional put that carries no creation time keeps the one the item
// stores, which is a read per put, and the read's response items are matched back
// to the puts by key. That match is on the key *value*, not the text the runtime
// rendered: DynamoDB stores Number attribute values in a canonical form and
// answers in that form, so a key this runtime spelled `1e+21` names the item
// stored as `1000000000000000000000`. Matching the raw text let the response item
// answer nothing, and the write stamped the clock over an existing creation time.
//
// Two puts on one key are two writes of one item, which `TransactWriteItems`
// rejects on its own; `BatchGetItem` refuses duplicate keys too, so the read must
// ask once and let the write own that rejection.
//
// The client below reproduces the service half of both rules — canonical Number
// text, and a duplicate-item rejection — so neither rule can be satisfied by the
// fake answering in whatever spelling the request used.

const HELD_TABLE = 'held_claims';
const TOKEN_TABLE = 'claimed_tokens';
const FIXED_NOW = '2026-01-02T03:04:05.000000006Z';
const SEEDED = '2019-05-06T07:08:09.000000001Z';
const DUPLICATE_ITEM_MESSAGE =
  'Transaction request cannot include multiple operations on one item';

const NumericClaim = defineModel({
  name: 'NumericClaim',
  table: { name: HELD_TABLE },
  keys: {
    partition: { attribute: 'PK', type: 'N' },
    sort: { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK', type: 'N', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'value', type: 'S', optional: true },
    { attribute: 'createdAt', type: 'S', roles: ['created_at'] },
    { attribute: 'updatedAt', type: 'S', roles: ['updated_at'] },
  ],
});

const NumericToken = defineModel({
  name: 'NumericToken',
  table: { name: TOKEN_TABLE },
  keys: {
    partition: { attribute: 'PK', type: 'N' },
    sort: { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK', type: 'N', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'value', type: 'S', optional: true },
    { attribute: 'createdAt', type: 'S', roles: ['created_at'] },
    { attribute: 'updatedAt', type: 'S', roles: ['updated_at'] },
  ],
});

/** The text DynamoDB stores for a Number attribute value: plain, canonical. */
function dynamoNumberText(text: string): string {
  const decimal = Number(text);
  if (!Number.isFinite(decimal)) return text;
  if (decimal === 0) return '0';
  // Expand the exponent exactly: `1e+21` is 1 followed by 21 zeros, not a
  // rounded double.
  const [mantissa = '', exponent = '0'] = text.split(/[eE]/);
  const [integerPart = '0', fractionPart = ''] = mantissa.split('.');
  const digits = `${integerPart}${fractionPart}`.replace(/^0+/, '');
  if (digits === '') return '0';
  const point = digits.length - fractionPart.length + Number(exponent);
  if (point <= 0) {
    return `0.${'0'.repeat(-point)}${digits}`.replace(/0+$/, '');
  }
  if (point >= digits.length) {
    return `${digits}${'0'.repeat(point - digits.length)}`;
  }
  const expanded = `${digits.slice(0, point)}.${digits.slice(point)}`;
  return expanded.replace(/\.?0+$/, '');
}

/** Rewrite every Number attribute value in a request the way DynamoDB stores it. */
function normalizeNumbers(value: unknown): unknown {
  if (Array.isArray(value))
    return value.map((entry) => normalizeNumbers(entry));
  if (value === null || typeof value !== 'object') return value;
  const entries = Object.entries(value as Record<string, unknown>);
  if (entries.length === 1 && entries[0]?.[0] === 'N') {
    const text = entries[0][1];
    if (typeof text === 'string') return { N: dynamoNumberText(text) };
  }
  return Object.fromEntries(
    entries.map(([name, entry]) => [name, normalizeNumbers(entry)]),
  );
}

/** Two operations on one item are refused by `TransactWriteItems`. */
function rejectDuplicateItems(
  items: ReadonlyArray<Record<string, unknown>>,
): void {
  const seen = new Set<string>();
  for (const item of items) {
    const op = (item['Put'] ??
      item['Delete'] ??
      item['Update'] ??
      item['ConditionCheck'] ??
      {}) as Record<string, unknown>;
    const payload = (op['Item'] ?? op['Key'] ?? {}) as Record<string, unknown>;
    const key = JSON.stringify([op['TableName'], payload['PK'], payload['SK']]);
    if (seen.has(key)) {
      const err = new Error(DUPLICATE_ITEM_MESSAGE);
      err.name = 'ValidationException';
      throw err;
    }
    seen.add(key);
  }
}

type Rebuilt = { input: unknown };

/** The untyped send of a client, so a wrapper can forward what it does not read. */
type Sending = {
  send: (command: never, options?: never) => Promise<unknown>;
};

function sender(ddb: DynamoDBClient): Sending['send'] {
  return (ddb as unknown as Sending).send.bind(ddb);
}

function rewritten<C extends { input: unknown }>(
  Command: new (input: never) => C,
  input: unknown,
): C {
  return new Command(input as never);
}

/**
 * A client that behaves like DynamoDB about Number attribute values and about
 * duplicate transaction items. Everything else goes to the stateful fake.
 */
function normalizingClient(inner: DynamoDBClient): DynamoDBClient {
  const send = (inner as unknown as { send: typeof inner.send }).send.bind(
    inner,
  );
  return {
    async send(command: Rebuilt, options?: unknown) {
      if (
        command instanceof GetItemCommand ||
        command instanceof PutItemCommand ||
        command instanceof BatchGetItemCommand ||
        command instanceof TransactWriteItemsCommand
      ) {
        const input = normalizeNumbers(command.input) as never;
        const rebuilt = rewritten(
          command.constructor as new (input: never) => Rebuilt,
          input,
        );
        if (rebuilt instanceof TransactWriteItemsCommand) {
          rejectDuplicateItems(
            (rebuilt.input.TransactItems ?? []) as unknown as Array<
              Record<string, unknown>
            >,
          );
        }
        return send(rebuilt as never, options as never);
      }
      return send(command as never, options as never);
    },
  } as unknown as DynamoDBClient;
}

async function seed(
  fake: StatefulDynamoDBFake,
  tableName: string,
  partitionKey: string,
  createdAt: string,
): Promise<void> {
  await fake.client.send(
    new PutItemCommand({
      TableName: tableName,
      Item: {
        PK: { N: dynamoNumberText(partitionKey) },
        SK: { S: 'STATE' },
        createdAt: { S: createdAt },
      },
    }),
  );
}

function storedCreatedAt(
  fake: StatefulDynamoDBFake,
  tableName: string,
  partitionKey: string,
): string {
  const wanted = dynamoNumberText(partitionKey);
  const item = fake
    .items(tableName)
    .find(
      (candidate) =>
        candidate['PK']?.['N'] === wanted && candidate['SK']?.['S'] === 'STATE',
    );
  assert.ok(item !== undefined, `the fake must have stored ${wanted}`);
  const created = item['createdAt'] as AttributeValue | undefined;
  assert.ok(created !== undefined && 'S' in created);
  return created.S ?? '';
}

function clientFor(ddb: DynamoDBClient): TheorydbClient {
  return new TheorydbClient(ddb, { now: () => FIXED_NOW })
    .register(NumericClaim)
    .register(NumericToken);
}

void test('a non-canonical Number key keeps the stored creation time', async () => {
  // `1e+21` is what `String(1e21)` renders; DynamoDB stores the same number as
  // 1000000000000000000000 and answers in that form.
  const { client: stateful, fake } = createStatefulDynamoDBClient();
  await seed(fake, HELD_TABLE, '1000000000000000000000', SEEDED);

  const theorydb = clientFor(normalizingClient(stateful));
  await theorydb.transactWrite([
    { kind: 'put', model: 'NumericClaim', item: { PK: 1e21, SK: 'STATE' } },
  ]);

  assert.equal(
    storedCreatedAt(fake, HELD_TABLE, '1000000000000000000000'),
    SEEDED,
    'a transaction whose key DynamoDB normalizes must keep the stored creation time',
  );
});

void test('an exponent-form small Number key keeps the stored creation time', async () => {
  // `String(1e-7)` is "1e-7"; DynamoDB stores it as 0.0000001.
  const { client: stateful, fake } = createStatefulDynamoDBClient();
  await seed(fake, HELD_TABLE, '0.0000001', SEEDED);

  const theorydb = clientFor(normalizingClient(stateful));
  await theorydb.transactWrite([
    { kind: 'put', model: 'NumericClaim', item: { PK: 1e-7, SK: 'STATE' } },
  ]);

  assert.equal(
    storedCreatedAt(fake, HELD_TABLE, '0.0000001'),
    SEEDED,
    'an exponent-form key must keep the stored creation time',
  );
});

void test('a canonical Number key keeps the stored creation time', async () => {
  const { client: stateful, fake } = createStatefulDynamoDBClient();
  await seed(fake, HELD_TABLE, '3', SEEDED);

  const theorydb = clientFor(normalizingClient(stateful));
  await theorydb.transactWrite([
    { kind: 'put', model: 'NumericClaim', item: { PK: 3, SK: 'STATE' } },
  ]);

  assert.equal(storedCreatedAt(fake, HELD_TABLE, '3'), SEEDED);
});

void test('a plain put with an exponent-form key keeps the stored creation time', async () => {
  const { client: stateful, fake } = createStatefulDynamoDBClient();
  await seed(fake, HELD_TABLE, '1000000', SEEDED);

  const theorydb = clientFor(normalizingClient(stateful));
  await theorydb.save('NumericClaim', {
    PK: 1e6,
    SK: 'STATE',
    value: 'written',
  });

  assert.equal(storedCreatedAt(fake, HELD_TABLE, '1000000'), SEEDED);
});

void test('two puts on one key read the key once', async () => {
  const { client: stateful, fake } = createStatefulDynamoDBClient();
  await seed(fake, HELD_TABLE, '7', SEEDED);

  const reads: BatchGetItemCommand[] = [];
  const writes: TransactWriteItemsCommand[] = [];
  const ddb = normalizingClient(stateful);
  const send = sender(ddb);
  const counted = {
    async send(command: Rebuilt, options?: unknown) {
      if (command instanceof BatchGetItemCommand) reads.push(command);
      if (command instanceof TransactWriteItemsCommand) writes.push(command);
      return send(command as never, options as never);
    },
  } as unknown as DynamoDBClient;

  const theorydb = clientFor(counted);
  await assert.rejects(
    () =>
      theorydb.transactWrite([
        {
          kind: 'put',
          model: 'NumericClaim',
          item: { PK: 7, SK: 'STATE', value: 'first' },
        },
        {
          kind: 'put',
          model: 'NumericClaim',
          item: { PK: 7, SK: 'STATE', value: 'second' },
        },
      ]),
    (err: Error) => {
      assert.match(
        err.message,
        new RegExp(DUPLICATE_ITEM_MESSAGE),
        'the transaction must reach TransactWriteItems\u2019 own duplicate-item rejection',
      );
      return true;
    },
  );

  assert.equal(reads.length, 1, 'both puts share one read request');
  assert.equal(
    reads[0]?.input.RequestItems?.[HELD_TABLE]?.Keys?.length,
    1,
    'one read asks for the key once',
  );
  assert.equal(
    writes.length,
    1,
    'the transaction\u2019s own write is attempted',
  );
  assert.equal(
    writes[0]?.input.TransactItems?.length,
    2,
    'both puts reach the write, unchanged',
  );
});

void test('creation-time reads are grouped per table', async () => {
  const { client: stateful, fake } = createStatefulDynamoDBClient();
  await seed(fake, HELD_TABLE, '8', SEEDED);
  const tokenStored = '2020-06-07T08:09:10.000000002Z';
  await seed(fake, TOKEN_TABLE, '9', tokenStored);

  const reads: BatchGetItemCommand[] = [];
  const ddb = normalizingClient(stateful);
  const send = sender(ddb);
  const counted = {
    async send(command: Rebuilt, options?: unknown) {
      if (command instanceof BatchGetItemCommand) reads.push(command);
      return send(command as never, options as never);
    },
  } as unknown as DynamoDBClient;

  const theorydb = clientFor(counted);
  await theorydb.transactWrite([
    { kind: 'put', model: 'NumericClaim', item: { PK: 8, SK: 'STATE' } },
    { kind: 'put', model: 'NumericToken', item: { PK: 9, SK: 'STATE' } },
  ]);

  assert.equal(reads.length, 2, 'one read request per table');
  const named = reads.map((command) =>
    Object.keys(command.input.RequestItems ?? {}),
  );
  assert.deepEqual(
    named,
    [[HELD_TABLE], [TOKEN_TABLE]],
    'each read names one table',
  );
  assert.deepEqual(
    reads.map(
      (command) =>
        command.input.RequestItems?.[
          Object.keys(command.input.RequestItems ?? {})[0] ?? ''
        ]?.Keys?.length,
    ),
    [1, 1],
    'each read carries its own table\u2019s key',
  );

  assert.equal(storedCreatedAt(fake, HELD_TABLE, '8'), SEEDED);
  assert.equal(storedCreatedAt(fake, TOKEN_TABLE, '9'), tokenStored);
});

void test('a GetItem key DynamoDB normalizes is the same item', async () => {
  // The single-put path never matched keys, so this is the control that keeps it
  // that way.
  const { client: stateful, fake } = createStatefulDynamoDBClient();
  await seed(fake, HELD_TABLE, '11', SEEDED);

  const theorydb = clientFor(normalizingClient(stateful));
  const got = await theorydb.get('NumericClaim', { PK: 11, SK: 'STATE' });
  assert.ok(got !== undefined);
  assert.equal(
    (got as Record<string, unknown>)['createdAt'],
    SEEDED,
    'a GetItem answers for the item its key names',
  );
});

const FramedClaim = defineModel({
  name: 'FramedClaim',
  table: { name: HELD_TABLE },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'value', type: 'S', optional: true },
    { attribute: 'createdAt', type: 'S', roles: ['created_at'] },
    { attribute: 'updatedAt', type: 'S', roles: ['updated_at'] },
  ],
});

void test('a key value holding the identity framing is a different key', async () => {
  // Scan row 09: the creation-time identity used to be `name=value` components
  // joined by NUL, so a value holding the separator plus the next component's
  // framing rendered the identity of a genuinely different key. Only one of the
  // two keys was read, and the other item was written with that item's stored
  // creation time.
  const { client: stateful, fake } = createStatefulDynamoDBClient();
  const framedFirst = `x\u0000SK=S:y`;
  const framedSecond = `y\u0000SK=S:z`;
  await fake.client.send(
    new PutItemCommand({
      TableName: HELD_TABLE,
      Item: {
        PK: { S: framedFirst },
        SK: { S: 'z' },
        createdAt: { S: SEEDED },
      },
    }),
  );
  await fake.client.send(
    new PutItemCommand({
      TableName: HELD_TABLE,
      Item: {
        PK: { S: 'x' },
        SK: { S: framedSecond },
        createdAt: { S: SEEDED },
      },
    }),
  );

  const reads: BatchGetItemCommand[] = [];
  const ddb = normalizingClient(stateful);
  const send = sender(ddb);
  const counted = {
    async send(command: BatchGetItemCommand, options?: unknown) {
      if (command instanceof BatchGetItemCommand) reads.push(command);
      return send(command as never, options as never);
    },
  } as unknown as DynamoDBClient;

  const theorydb = new TheorydbClient(counted, {
    now: () => FIXED_NOW,
  }).register(FramedClaim);

  await theorydb.transactWrite([
    { kind: 'put', model: 'FramedClaim', item: { PK: 'x', SK: framedSecond } },
    {
      kind: 'put',
      model: 'FramedClaim',
      item: { PK: framedFirst, SK: 'z' },
    },
  ]);

  assert.equal(reads.length, 1, 'one batched read serves both puts');
  const keys = (reads[0]?.input.RequestItems?.[HELD_TABLE]?.Keys ??
    []) as Array<Record<string, AttributeValue>>;
  assert.equal(
    keys.length,
    2,
    'two distinct keys must both be read: a framed value must not merge them',
  );
});
