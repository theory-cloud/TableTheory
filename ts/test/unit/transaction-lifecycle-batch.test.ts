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

// A transactional put that carries no creation time keeps the creation time the
// item already stores, which is a read per put. Those reads are batched and they
// carry the caller's send options: a transaction held to a deadline must not
// spend it on one round trip per put, and a deadline that has already passed must
// fail the write before anything is sent.
//
// The counting client below answers both questions — how many read requests a
// transaction makes, and whether the reads carry the caller's abort signal.

const TABLE_NAME = 'held_claims';
const FIXED_NOW = '2026-01-02T03:04:05.000000006Z';

const HeldClaim = defineModel({
  name: 'HeldClaim',
  table: { name: TABLE_NAME },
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

function claimKey(index: number): { PK: string; SK: string } {
  return { PK: `CLAIM#${String(index).padStart(3, '0')}`, SK: 'STATE' };
}

type Counted = {
  client: DynamoDBClient;
  state: { sent: unknown[]; reads: unknown[] };
  fake: StatefulDynamoDBFake;
};

/** A client that records the request shape of every command it is given. */
function countingClient(): Counted {
  const { client: stateful, fake } = createStatefulDynamoDBClient();
  const state = { sent: [] as unknown[], reads: [] as unknown[] };
  const send = (
    stateful as unknown as {
      send: (cmd: unknown, opts?: unknown) => Promise<unknown>;
    }
  ).send.bind(stateful);

  const client = {
    async send(command: unknown, options?: unknown) {
      state.sent.push(command);
      if (
        command instanceof GetItemCommand ||
        command instanceof BatchGetItemCommand
      ) {
        state.reads.push(command);
      }
      return send(command, options);
    },
  } as unknown as DynamoDBClient;

  return { client, state, fake };
}

/** Seed an item whose creation time is already stored, bypassing the client. */
async function seedClaim(
  fake: StatefulDynamoDBFake,
  PK: string,
  createdAt: string,
): Promise<void> {
  await fake.client.send(
    new PutItemCommand({
      TableName: TABLE_NAME,
      Item: { PK: { S: PK }, SK: { S: 'STATE' }, createdAt: { S: createdAt } },
    }),
  );
}

function storedCreatedAt(fake: StatefulDynamoDBFake, PK: string): string {
  const item = fake
    .items(TABLE_NAME)
    .find(
      (candidate) =>
        candidate['PK']?.['S'] === PK && candidate['SK']?.['S'] === 'STATE',
    );
  assert.ok(item !== undefined, `the fake must have stored ${PK}`);
  const created = item['createdAt'] as AttributeValue | undefined;
  assert.ok(
    created !== undefined && 'S' in created,
    `${PK} must carry a creation time`,
  );
  return created.S ?? '';
}

function clientFor(client: DynamoDBClient, now = FIXED_NOW): TheorydbClient {
  return new TheorydbClient(client, { now: () => now }).register(HeldClaim);
}

const batchGets = (state: { reads: unknown[] }): BatchGetItemCommand[] =>
  state.reads.filter(
    (cmd): cmd is BatchGetItemCommand => cmd instanceof BatchGetItemCommand,
  );

const getItems = (state: { reads: unknown[] }): GetItemCommand[] =>
  state.reads.filter(
    (cmd): cmd is GetItemCommand => cmd instanceof GetItemCommand,
  );

const transactWrites = (state: {
  sent: unknown[];
}): TransactWriteItemsCommand[] =>
  state.sent.filter(
    (cmd): cmd is TransactWriteItemsCommand =>
      cmd instanceof TransactWriteItemsCommand,
  );

void test('a 54-put transaction reads the creation times in one request', async () => {
  const claimCount = 54;
  const { client, state, fake } = countingClient();
  const seeded: string[] = [];
  for (let index = 0; index < claimCount; index += 1) {
    const { PK } = claimKey(index);
    const storedAt = `2019-05-06T07:08:${String(index).padStart(2, '0')}.00000000${index % 10}Z`;
    seeded.push(storedAt);
    await seedClaim(fake, PK, storedAt);
  }

  const theorydb = clientFor(client);
  await theorydb.transactWrite(
    Array.from({ length: claimCount }, (_, index) => ({
      kind: 'put' as const,
      model: 'HeldClaim' as const,
      item: { ...claimKey(index), value: 're-held' },
    })),
  );

  assert.equal(
    batchGets(state).length,
    1,
    '54 puts must cost one read request',
  );
  assert.equal(
    getItems(state).length,
    0,
    'no put may cost its own read request',
  );
  const request = batchGets(state)[0];
  assert.equal(
    request?.input.RequestItems?.[TABLE_NAME]?.Keys?.length,
    claimCount,
    'one request carries every key',
  );
  assert.equal(
    request?.input.RequestItems?.[TABLE_NAME]?.ConsistentRead,
    true,
    'the read must see what the previous write stored',
  );
  assert.equal(
    transactWrites(state).length,
    1,
    'the transaction is still one write',
  );

  for (let index = 0; index < claimCount; index += 1) {
    assert.equal(
      storedCreatedAt(fake, claimKey(index).PK),
      seeded[index],
      're-holding a claim must keep the creation time it already stored',
    );
  }
});

void test('a put the read does not answer for is the creation', async () => {
  const { client, state, fake } = countingClient();
  const { PK } = claimKey(0);
  await seedClaim(fake, PK, '2019-05-06T07:08:09.000000001Z');

  const theorydb = clientFor(client);
  await theorydb.transactWrite([
    { kind: 'put', model: 'HeldClaim', item: { PK, SK: 'STATE' } },
    { kind: 'put', model: 'HeldClaim', item: { PK: 'CLAIM#NEW', SK: 'STATE' } },
  ]);

  assert.equal(batchGets(state).length, 1, 'both puts share one read request');
  assert.equal(
    storedCreatedAt(fake, PK),
    '2019-05-06T07:08:09.000000001Z',
    'an existing item keeps its creation time',
  );
  assert.equal(
    storedCreatedAt(fake, 'CLAIM#NEW'),
    FIXED_NOW,
    'a new item takes the clock',
  );
});

void test('an execute context that has already ended fails before any read', async () => {
  const { client, state, fake } = countingClient();
  await seedClaim(fake, claimKey(0).PK, '2019-05-06T07:08:09.000000001Z');

  const controller = new AbortController();
  const reason = new Error('execute deadline passed');
  controller.abort(reason);

  const theorydb = clientFor(client).withSendOptions({
    abortSignal: controller.signal,
  });
  await assert.rejects(
    () =>
      theorydb.transactWrite([
        { kind: 'put', model: 'HeldClaim', item: { ...claimKey(0) } },
      ]),
    (err) => err === reason,
  );

  assert.equal(
    state.reads.length,
    0,
    'no read may be sent past a spent deadline',
  );
  assert.equal(
    transactWrites(state).length,
    0,
    'no write may be sent past a spent deadline',
  );
});

void test('a deadline that ends mid-read stops the transaction there', async () => {
  const { client, state, fake } = countingClient();
  await seedClaim(fake, claimKey(0).PK, '2019-05-06T07:08:09.000000001Z');

  // The read that is in flight when the signal fires rejects, and the
  // transaction must not go on to commit.
  const controller = new AbortController();
  const inner = client as unknown as {
    send: (cmd: unknown, opts?: unknown) => Promise<unknown>;
  };
  const send = inner.send.bind(inner);
  const abortingClient = {
    async send(command: unknown, options?: unknown) {
      if (command instanceof BatchGetItemCommand) {
        controller.abort(new Error('read cut short'));
      }
      return send(command, options);
    },
  } as unknown as DynamoDBClient;

  const theorydb = clientFor(abortingClient).withSendOptions({
    abortSignal: controller.signal,
  });
  await assert.rejects(
    () =>
      theorydb.transactWrite([
        { kind: 'put', model: 'HeldClaim', item: { ...claimKey(0) } },
      ]),
    /read cut short|aborted/,
  );
  assert.equal(
    batchGets(state).length,
    1,
    'the interrupted read is the batched one',
  );
  assert.equal(
    transactWrites(state).length,
    0,
    'a transaction whose read was cut short must not commit',
  );
});
void test('an abort during the retry wait settles the transaction at once', async () => {
  const { client, state, fake } = countingClient();
  await seedClaim(fake, claimKey(0).PK, '2019-05-06T07:08:09.000000001Z');

  // Every read comes back unprocessed, so the transaction is always inside the
  // wait that follows one. The abort lands in the third wait — the 400 ms one —
  // and the write must settle there, without the rest of the backoff, without
  // another read, and without the commit.
  const controller = new AbortController();
  const reason = new Error('execute deadline passed during the retry wait');
  let retryReads = 0;
  let abortedAt = 0;
  const inner = client as unknown as {
    send: (cmd: unknown, opts?: unknown) => Promise<unknown>;
  };
  const send = inner.send.bind(inner);
  const unprocessedClient = {
    async send(command: unknown, options?: unknown) {
      if (!(command instanceof BatchGetItemCommand)) {
        return send(command, options);
      }
      retryReads += 1;
      if (retryReads === 3) {
        setTimeout(() => {
          abortedAt = Date.now();
          controller.abort(reason);
        }, 20);
      }
      const requested = command.input.RequestItems?.[TABLE_NAME]?.Keys ?? [];
      return {
        $metadata: {},
        UnprocessedKeys: { [TABLE_NAME]: { Keys: requested } },
      };
    },
  } as unknown as DynamoDBClient;

  const theorydb = clientFor(unprocessedClient).withSendOptions({
    abortSignal: controller.signal,
  });

  await assert.rejects(
    () =>
      theorydb.transactWrite([
        { kind: 'put', model: 'HeldClaim', item: { ...claimKey(0) } },
      ]),
    (err) => err === reason,
  );
  const settledAfterAbort = Date.now() - abortedAt;

  assert.ok(abortedAt > 0, 'the abort must have landed inside a wait');
  assert.ok(
    settledAfterAbort < 150,
    `the write must settle on the abort, not on the remaining backoff (waited ${settledAfterAbort}ms)`,
  );
  assert.equal(retryReads, 3, 'no read may follow the abort');
  assert.equal(
    transactWrites(state).length,
    0,
    'a transaction aborted during the retry wait must not commit',
  );
});
