import assert from 'node:assert/strict';

import {
  CreateTableCommand,
  DescribeTableCommand,
  DynamoDBClient,
  ListTablesCommand,
} from '@aws-sdk/client-dynamodb';

import { TheorydbClient } from '../../src/client.js';
import { defineModel } from '../../src/model.js';

const endpoint = process.env.DYNAMODB_ENDPOINT ?? 'http://localhost:8000';
const skipIntegration =
  process.env.SKIP_INTEGRATION === 'true' ||
  process.env.SKIP_INTEGRATION === '1';

const ddb = new DynamoDBClient({
  region: process.env.AWS_REGION ?? 'us-east-1',
  endpoint,
  credentials: {
    accessKeyId: process.env.AWS_ACCESS_KEY_ID ?? 'dummy',
    secretAccessKey: process.env.AWS_SECRET_ACCESS_KEY ?? 'dummy',
  },
});

const AtomicPrimitives = defineModel({
  name: 'AtomicPrimitivesIntegration',
  table: { name: 'atomic_primitives_integration' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'counter', type: 'N', optional: true },
    { attribute: 'floor', type: 'N', optional: true },
  ],
});

// One test run's partition, so a rerun never starts from a warm counter and the
// assertion on 1..N stays a statement about this run.
function partition(prefix: string): string {
  return `${prefix}#${Date.now()}#${process.pid}`;
}

async function ensureTable(): Promise<void> {
  const tableName = 'atomic_primitives_integration';
  try {
    await ddb.send(new DescribeTableCommand({ TableName: tableName }));
    return;
  } catch {
    // continue
  }

  try {
    await ddb.send(
      new CreateTableCommand({
        TableName: tableName,
        AttributeDefinitions: [
          { AttributeName: 'PK', AttributeType: 'S' },
          { AttributeName: 'SK', AttributeType: 'S' },
        ],
        KeySchema: [
          { AttributeName: 'PK', KeyType: 'HASH' },
          { AttributeName: 'SK', KeyType: 'RANGE' },
        ],
        BillingMode: 'PAY_PER_REQUEST',
      }),
    );
  } catch (err) {
    const name = (err as { name?: string }).name;
    if (name !== 'ResourceInUseException') throw err;
  }
}

try {
  try {
    await ddb.send(new ListTablesCommand({ Limit: 1 }));
  } catch (err) {
    if (skipIntegration) {
      console.warn(
        `Skipping TS atomic-primitive integration tests (SKIP_INTEGRATION set; endpoint: ${endpoint})`,
      );
      process.exit(0);
    }
    throw err;
  }

  await ensureTable();
  const theorydb = new TheorydbClient(ddb).register(AtomicPrimitives);

  // N concurrent increments of one attribute, with no read-modify-write
  // anywhere, must produce N distinct values covering exactly 1..N.
  {
    const key = { PK: partition('INCREMENT#CONCURRENT'), SK: 'STATE' };
    const workers = 25;
    const values = await Promise.all(
      Array.from({ length: workers }, () =>
        theorydb.increment('AtomicPrimitivesIntegration', key, 'counter'),
      ),
    );

    const seen = new Set(values);
    assert.equal(
      seen.size,
      workers,
      'two concurrent increments returned the same value',
    );
    for (let expected = 1; expected <= workers; expected += 1) {
      assert.ok(
        seen.has(expected),
        `the concurrent increments must cover ${expected}`,
      );
    }

    const stored = (await theorydb.get('AtomicPrimitivesIntegration', key)) as {
      counter?: number | string;
    };
    assert.equal(Number(stored.counter), workers);
  }

  // Writers proposing values in arbitrary order converge on the highest
  // proposal, and a losing proposal is a report rather than an error.
  {
    const key = { PK: partition('ADVANCE#CONCURRENT'), SK: 'STATE' };
    const proposals = [40, 10, 70, 70, 30, 100, 20, 100, 5, 60, 50, 90, 80, 65];
    const highest = Math.max(...proposals);

    const results = await Promise.all(
      proposals.map((value) =>
        theorydb.advance('AtomicPrimitivesIntegration', key, 'floor', value),
      ),
    );

    const proposed = new Set(proposals);
    for (const result of results) {
      assert.ok(
        proposed.has(result.value),
        `advance reported ${result.value}, which no writer proposed`,
      );
    }

    const stored = (await theorydb.get('AtomicPrimitivesIntegration', key)) as {
      floor?: number | string;
    };
    assert.equal(
      Number(stored.floor),
      highest,
      'the floor must converge on the highest proposal and never move backwards',
    );

    const noOp = await theorydb.advance(
      'AtomicPrimitivesIntegration',
      key,
      'floor',
      highest - 1,
    );
    assert.equal(noOp.advanced, false, 'advancing backwards must be a no-op');
    assert.equal(noOp.value, highest);

    const advanced = await theorydb.advance(
      'AtomicPrimitivesIntegration',
      key,
      'floor',
      highest + 1,
    );
    assert.equal(advanced.advanced, true);
    assert.equal(advanced.value, highest + 1);
  }

  console.log('atomic-primitives integration (ts): ok');
} catch (err) {
  if (skipIntegration) {
    console.warn(
      `Skipping TS atomic-primitive integration tests (${String(err)}; endpoint: ${endpoint})`,
    );
    process.exit(0);
  }
  throw err;
}
