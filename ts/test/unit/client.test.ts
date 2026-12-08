import assert from 'node:assert/strict';
import test from 'node:test';

import {
  BatchGetItemCommand,
  BatchWriteItemCommand,
  ConditionalCheckFailedException,
  DeleteItemCommand,
  GetItemCommand,
  PutItemCommand,
  QueryCommand,
  TransactionCanceledException,
  TransactWriteItemsCommand,
  UpdateItemCommand,
  type DynamoDBClient,
} from '@aws-sdk/client-dynamodb';

import { TheorydbClient } from '../../src/client.js';
import { hasTheorydbErrorCode, TheorydbError } from '../../src/errors.js';
import { defineModel } from '../../src/model.js';
import { createDeterministicEncryptionProvider } from '../../src/testkit/index.js';
import type { TransactAction } from '../../src/transaction.js';

const User = defineModel({
  name: 'User',
  table: { name: 'users_contract' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'nickname', type: 'S', optional: true, omit_empty: true },
    { attribute: 'alias', type: 'S', optional: true, omit_empty: true },
    { attribute: 'displayName', type: 'S', optional: true },
    { attribute: 'createdAt', type: 'S', roles: ['created_at'] },
    { attribute: 'updatedAt', type: 'S', roles: ['updated_at'] },
    { attribute: 'version', type: 'N', roles: ['version'] },
  ],
});

const EncryptedUser = defineModel({
  name: 'EncryptedUser',
  table: { name: 'users_contract' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'secret', type: 'S', encryption: { v: 1 } },
  ],
});

const ReleaseStateActual = defineModel({
  name: 'ReleaseStateActual',
  table: { name: 'release_state_contract' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  write_policy: {
    mode: 'mutable',
    protected_attributes: ['pinnedReleaseId'],
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'status', type: 'S', optional: true },
    { attribute: 'pinnedReleaseId', type: 'S', optional: true },
    { attribute: 'updatedAt', type: 'S', roles: ['updated_at'] },
    { attribute: 'version', type: 'N', roles: ['version'] },
  ],
});

const ReleaseStateEvent = defineModel({
  name: 'ReleaseStateEvent',
  table: { name: 'release_state_contract' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  write_policy: {
    mode: 'write_once',
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'releaseId', type: 'S', optional: true },
    { attribute: 'eventType', type: 'S', optional: true },
  ],
});

const NoVersionModel = defineModel({
  name: 'NoVersionModel',
  table: { name: 'no_version_contract' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'label', type: 'S', optional: true },
  ],
});

class StubDdb {
  // The commands these tests assert on, i.e. the writes the client issues.
  sent: unknown[] = [];
  // The creation-time resolution reads a managed write issues first. They are
  // recorded here rather than in `sent` so an assertion about the write stays
  // an assertion about the write; `resolvesCreationTime` observes them.
  reads: unknown[] = [];
  calls = 0;

  constructor(
    private readonly handler: (cmd: unknown, call: number) => unknown,
  ) {}

  /**
   * Whether a command is a managed write's creation-time read.
   *
   * A single put asks with GetItem; a transaction asks for every put at once with
   * BatchGetItem, which is also how a caller's own batchGet is sent — the two are
   * told apart by the managed attribute the creation-time read projects.
   */
  private isCreationTimeRead(cmd: unknown): boolean {
    if (cmd instanceof GetItemCommand) return true;
    if (cmd instanceof BatchGetItemCommand) {
      return Object.values(cmd.input.RequestItems ?? {}).some(
        (request) =>
          request.ExpressionAttributeNames?.['#created_at'] !== undefined,
      );
    }
    return false;
  }

  async send(cmd: unknown): Promise<unknown> {
    if (this.isCreationTimeRead(cmd)) {
      // The creation-time read is recorded apart from the write the assertions
      // below describe.
      this.reads.push(cmd);
      try {
        return this.handler(cmd, this.calls);
      } catch (err) {
        // A handler that refuses the commands it does not model still has to
        // answer this read: these stubs stand for an item that does not exist
        // yet, which is the creating write the tests describe.
        if (err instanceof Error && err.message === 'unexpected') {
          return cmd instanceof BatchGetItemCommand
            ? { Responses: {}, UnprocessedKeys: {} }
            : {};
        }
        throw err;
      }
    }
    this.calls += 1;
    this.sent.push(cmd);
    return this.handler(cmd, this.calls);
  }
}

{
  const ddb = new StubDdb(() => ({}));
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );

  await client.create('User', { PK: 'A', SK: 'B' }, { ifNotExists: true });
  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof PutItemCommand);
  assert.equal(cmd.input.TableName, 'users_contract');
  assert.equal(cmd.input.ConditionExpression, 'attribute_not_exists(#pk)');
  assert.deepEqual(cmd.input.ExpressionAttributeNames, { '#pk': 'PK' });
}

{
  const ddb = new StubDdb(() => ({}));
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateEvent,
  );

  await client.create('ReleaseStateEvent', {
    PK: 'RELEASE#service-a',
    SK: 'EVENT#1',
    eventType: 'promoted',
  });
  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof PutItemCommand);
  assert.equal(cmd.input.ConditionExpression, 'attribute_not_exists(#pk)');
  assert.deepEqual(cmd.input.ExpressionAttributeNames, { '#pk': 'PK' });
}

{
  const ddb = new StubDdb(() => ({}));
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateActual,
  );

  await client.create('ReleaseStateActual', {
    PK: 'RELEASE#service-a',
    SK: 'ACTUAL',
    status: 'active',
    pinnedReleaseId: 'rel_001',
  });
  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof PutItemCommand);
  assert.equal(cmd.input.ConditionExpression, 'attribute_not_exists(#pk)');
  assert.deepEqual(cmd.input.ExpressionAttributeNames, { '#pk': 'PK' });
}

{
  const err = new ConditionalCheckFailedException({
    $metadata: {},
    message: 'no',
  });
  const ddb = new StubDdb(() => {
    throw err;
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  await assert.rejects(
    () => client.create('User', { PK: 'A', SK: 'B' }, { ifNotExists: true }),
    (e) =>
      e instanceof TheorydbError &&
      e.code === 'ErrConditionFailed' &&
      !hasTheorydbErrorCode(e, 'ErrVersionConflict'),
  );
}

{
  const err = new ConditionalCheckFailedException({
    $metadata: {},
    message: 'stale',
  });
  const ddb = new StubDdb(() => {
    throw err;
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  await assert.rejects(
    () =>
      client.update('User', { PK: 'A', SK: 'B', nickname: 'x', version: 0 }, [
        'nickname',
      ]),
    (e) =>
      e instanceof TheorydbError &&
      e.code === 'ErrConditionFailed' &&
      hasTheorydbErrorCode(e, 'ErrConditionFailed') &&
      hasTheorydbErrorCode(e, 'ErrVersionConflict'),
  );
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof GetItemCommand) {
      return { Item: { PK: { S: 'A' }, SK: { S: 'B' }, version: { N: '1' } } };
    }
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  const got = await client.get('User', { PK: 'A', SK: 'B' });
  assert.equal(got.PK, 'A');
  assert.equal(got.version, '1');
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof GetItemCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  await assert.rejects(
    () => client.get('User', { PK: 'A', SK: 'B' }),
    (e) => e instanceof TheorydbError && e.code === 'ErrItemNotFound',
  );
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof GetItemCommand) {
      return { Item: { PK: { S: 'A' }, SK: { S: 'B' }, version: { N: '1' } } };
    }
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  const got = await client.getOrNull('User', { PK: 'A', SK: 'B' });
  assert.ok(got);
  assert.equal(got.PK, 'A');
  assert.equal(got.version, '1');
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof GetItemCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  const got = await client.getOrNull('User', { PK: 'A', SK: 'B' });
  assert.equal(got, null);
}

{
  const ddb = new StubDdb(() => {
    throw new TheorydbError('ErrInvalidModel', 'boom');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  await assert.rejects(
    () => client.getOrNull('User', { PK: 'A', SK: 'B' }),
    (e) => e instanceof TheorydbError && e.code === 'ErrInvalidModel',
  );
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof PutItemCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  await client.save('User', { PK: 'A', SK: 'B', nickname: 'saved' });
  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof PutItemCommand);
  assert.equal(cmd.input.ConditionExpression, undefined);
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof UpdateItemCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );

  await assert.rejects(
    () =>
      client.update('User', { PK: 'A', SK: 'B', nickname: 'x' }, ['nickname']),
    (e) => e instanceof TheorydbError && e.code === 'ErrInvalidModel',
  );

  await assert.rejects(
    () => client.update('User', { PK: 'A', SK: 'B', version: 0 }, ['PK']),
    (e) => e instanceof TheorydbError && e.code === 'ErrInvalidModel',
  );

  await client.update('User', { PK: 'A', SK: 'B', nickname: '', version: 0 }, [
    'nickname',
  ]);
  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof UpdateItemCommand);
  assert.ok(cmd.input.UpdateExpression?.includes('REMOVE'));
  assert.ok(cmd.input.UpdateExpression?.includes('ADD #ver :inc'));
}

{
  const ddb = new StubDdb(() => {
    throw new Error('write_once mutation should not send');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateEvent,
  );

  await assert.rejects(
    () =>
      client.update(
        'ReleaseStateEvent',
        { PK: 'RELEASE#service-a', SK: 'EVENT#1', eventType: 'mutated' },
        ['eventType'],
      ),
    (e) => e instanceof TheorydbError && e.code === 'ErrImmutableModelMutation',
  );
  await assert.rejects(
    () =>
      client.save('ReleaseStateEvent', {
        PK: 'RELEASE#service-a',
        SK: 'EVENT#1',
        eventType: 'overwritten',
      }),
    (e) => e instanceof TheorydbError && e.code === 'ErrImmutableModelMutation',
  );
  await assert.rejects(
    () =>
      client.batchWrite('ReleaseStateEvent', {
        puts: [{ PK: 'RELEASE#service-a', SK: 'EVENT#2' }],
      }),
    (e) => e instanceof TheorydbError && e.code === 'ErrImmutableModelMutation',
  );
  assert.equal(ddb.sent.length, 0);
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof UpdateItemCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateActual,
  );

  await client.update(
    'ReleaseStateActual',
    { PK: 'RELEASE#service-a', SK: 'ACTUAL', status: 'warming', version: 0 },
    ['status'],
  );
  assert.ok(ddb.sent[0] instanceof UpdateItemCommand);

  await assert.rejects(
    () =>
      client.update(
        'ReleaseStateActual',
        {
          PK: 'RELEASE#service-a',
          SK: 'ACTUAL',
          pinnedReleaseId: 'rel_002',
          version: 1,
        },
        ['pinnedReleaseId'],
      ),
    (e) => e instanceof TheorydbError && e.code === 'ErrProtectedFieldMutation',
  );
  await assert.rejects(
    () =>
      client.update(
        'ReleaseStateActual',
        { PK: 'RELEASE#service-a', SK: 'ACTUAL', status: 'active', version: 1 },
        ['status'],
        { protectedAttributes: ['status'] },
      ),
    (e) => e instanceof TheorydbError && e.code === 'ErrProtectedFieldMutation',
  );
  assert.equal(ddb.sent.length, 1);
}

{
  const ddb = new StubDdb(() => {
    throw new Error('protected overwrite should not send');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateActual,
  );

  await assert.rejects(
    () =>
      client.save('ReleaseStateActual', {
        PK: 'RELEASE#service-a',
        SK: 'ACTUAL',
        status: 'active',
        pinnedReleaseId: 'rel_002',
      }),
    (e) => e instanceof TheorydbError && e.code === 'ErrProtectedFieldMutation',
  );
  await assert.rejects(
    () =>
      client.batchWrite('ReleaseStateActual', {
        puts: [
          {
            PK: 'RELEASE#service-a',
            SK: 'ACTUAL',
            status: 'active',
            pinnedReleaseId: 'rel_002',
          },
        ],
      }),
    (e) => e instanceof TheorydbError && e.code === 'ErrProtectedFieldMutation',
  );
  assert.equal(ddb.sent.length, 0);
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof DeleteItemCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  await client.delete('User', { PK: 'A', SK: 'B' });
  assert.ok(ddb.sent[0] instanceof DeleteItemCommand);
}

{
  const ddb = new StubDdb(() => {
    throw new Error('write_once delete should not send');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateEvent,
  );
  await assert.rejects(
    () =>
      client.delete('ReleaseStateEvent', {
        PK: 'RELEASE#service-a',
        SK: 'EVENT#1',
      }),
    (e) => e instanceof TheorydbError && e.code === 'ErrImmutableModelMutation',
  );
  assert.equal(ddb.sent.length, 0);
}

{
  const ddb = new StubDdb((cmd, call) => {
    if (cmd instanceof BatchGetItemCommand) {
      if (call === 1) {
        const pending = cmd.input.RequestItems?.users_contract?.Keys ?? [];
        return {
          Responses: {
            users_contract: [
              { PK: { S: 'A' }, SK: { S: '1' }, version: { N: '0' } },
            ],
          },
          UnprocessedKeys: { users_contract: { Keys: pending.slice(1) } },
        };
      }
      return {
        Responses: {
          users_contract: [
            { PK: { S: 'A' }, SK: { S: '2' }, version: { N: '0' } },
          ],
        },
        UnprocessedKeys: {},
      };
    }
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  const res = await client.batchGet(
    'User',
    [
      { PK: 'A', SK: '1' },
      { PK: 'A', SK: '2' },
    ],
    {
      maxAttempts: 2,
      baseDelayMs: 0,
    },
  );
  assert.equal(res.items.length, 2);
  assert.equal(res.unprocessedKeys.length, 0);
}

{
  const ddb = new StubDdb((cmd, call) => {
    if (cmd instanceof BatchWriteItemCommand) {
      if (call === 1) {
        return { UnprocessedItems: cmd.input.RequestItems };
      }
      return { UnprocessedItems: {} };
    }
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  const res = await client.batchWrite(
    'User',
    { puts: [{ PK: 'A', SK: '1' }], deletes: [{ PK: 'A', SK: '2' }] },
    { maxAttempts: 2, baseDelayMs: 0 },
  );
  assert.equal(res.unprocessed.length, 0);
}

{
  const tce = new TransactionCanceledException({
    $metadata: {},
    message: 'x',
    CancellationReasons: [{ Code: 'ConditionalCheckFailed', Message: 'x' }],
  });
  const ddb = new StubDdb(() => {
    throw tce;
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  await assert.rejects(
    () =>
      client.transactWrite([
        { kind: 'put', model: 'User', item: { PK: 'A', SK: '1' } },
      ]),
    (e) => e instanceof TheorydbError && e.code === 'ErrConditionFailed',
  );
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof TransactWriteItemsCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  await client.transactWrite([
    {
      kind: 'put',
      model: 'User',
      item: { PK: 'A', SK: '1' },
      ifNotExists: true,
    },
    { kind: 'delete', model: 'User', key: { PK: 'A', SK: '1' } },
    {
      kind: 'update',
      model: 'User',
      key: { PK: 'A', SK: '1' },
      updateExpression: 'ADD #v :inc',
      conditionExpression: 'attribute_exists(PK)',
      expressionAttributeNames: { '#v': 'version' },
      expressionAttributeValues: { ':inc': { N: '1' } },
    },
    {
      kind: 'condition',
      model: 'User',
      key: { PK: 'A', SK: '1' },
      conditionExpression: 'attribute_exists(PK)',
    },
  ]);
  assert.ok(ddb.sent[0] instanceof TransactWriteItemsCommand);
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof TransactWriteItemsCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );

  await client.transactWrite([
    {
      kind: 'update',
      model: 'User',
      key: { PK: 'A', SK: '1' },
      updateFn: (u) => {
        u.add('version', 1);
        u.setIfNotExists(
          'createdAt',
          undefined,
          '2026-01-23T00:00:00.000000000Z',
        );
        u.conditionNotExists('version').orCondition('version', '<', 100);
      },
    },
  ]);

  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof TransactWriteItemsCommand);
  assert.equal(cmd.input.TransactItems?.length, 1);
  const update = cmd.input.TransactItems?.[0]?.Update;
  assert.equal(update?.TableName, 'users_contract');
  assert.ok(update?.UpdateExpression?.includes('ADD'));
  assert.ok(update?.UpdateExpression?.includes('if_not_exists'));
  assert.ok(update?.ConditionExpression?.includes('attribute_not_exists'));
  assert.ok(update?.ConditionExpression?.includes('<'));
}

void test('TransactModelUpdate selects only explicit fields', async (t) => {
  const now = '2026-07-31T12:34:56.123456789Z';
  const cases = [
    {
      name: 'selected empty omit_empty field is removed',
      item: { PK: 'A', SK: '1', nickname: '' },
      fields: ['nickname'],
      expectedExpression: 'SET #u1 = :u1 REMOVE #u2',
      expectedNames: { '#u1': 'updatedAt', '#u2': 'nickname' },
      expectedValues: { ':u1': { S: now } },
    },
    {
      name: 'selected non-empty field is set',
      item: { PK: 'A', SK: '1', nickname: 'present', alias: '' },
      fields: ['nickname', 'alias'],
      expectedExpression: 'SET #u1 = :u1, #u2 = :u2 REMOVE #u3',
      expectedNames: {
        '#u1': 'updatedAt',
        '#u2': 'nickname',
        '#u3': 'alias',
      },
      expectedValues: { ':u1': { S: now }, ':u2': { S: 'present' } },
    },
    {
      name: 'selected empty non-omit_empty field is set',
      item: { PK: 'A', SK: '1', nickname: '', displayName: '' },
      fields: ['nickname', 'displayName'],
      expectedExpression: 'SET #u1 = :u1, #u3 = :u2 REMOVE #u2',
      expectedNames: {
        '#u1': 'updatedAt',
        '#u2': 'nickname',
        '#u3': 'displayName',
      },
      expectedValues: { ':u1': { S: now }, ':u2': { S: '' } },
    },
    {
      name: 'unselected fields are untouched',
      item: {
        PK: 'A',
        SK: '1',
        nickname: '',
        alias: 'not-selected',
        displayName: 'not-selected',
      },
      fields: ['nickname'],
      expectedExpression: 'SET #u1 = :u1 REMOVE #u2',
      expectedNames: { '#u1': 'updatedAt', '#u2': 'nickname' },
      expectedValues: { ':u1': { S: now } },
    },
  ] as const;

  for (const tc of cases) {
    await t.test(tc.name, async () => {
      const ddb = new StubDdb((cmd) => {
        if (cmd instanceof TransactWriteItemsCommand) return {};
        throw new Error('unexpected');
      });
      const client = new TheorydbClient(ddb as unknown as DynamoDBClient, {
        now: () => now,
      }).register(User);

      await client.transactWrite([
        {
          kind: 'update',
          model: 'User',
          item: tc.item,
          fields: tc.fields,
        },
      ]);

      const cmd = ddb.sent[0];
      assert.ok(cmd instanceof TransactWriteItemsCommand, tc.name);
      const update = cmd.input.TransactItems?.[0]?.Update;
      assert.equal(update?.UpdateExpression, tc.expectedExpression, tc.name);
      assert.deepEqual(
        update?.ExpressionAttributeNames,
        tc.expectedNames,
        tc.name,
      );
      assert.deepEqual(
        update?.ExpressionAttributeValues,
        tc.expectedValues,
        tc.name,
      );
    });
  }
});

void test('TransactModelUpdate rejects lifecycle-owned fields', async (t) => {
  const cases = [
    {
      field: 'createdAt',
      value: 'caller-value',
      message: 'Cannot update lifecycle timestamp field: createdAt',
    },
    {
      field: 'updatedAt',
      value: 'caller-value',
      message: 'Cannot update lifecycle timestamp field: updatedAt',
    },
    {
      field: 'version',
      value: 7,
      message: 'Do not include version in update fields: version',
    },
  ] as const;

  for (const tc of cases) {
    await t.test(tc.field, async () => {
      const ddb = new StubDdb(() => {
        throw new Error('lifecycle field update should not send');
      });
      const client = new TheorydbClient(
        ddb as unknown as DynamoDBClient,
      ).register(User);

      await assert.rejects(
        () =>
          client.transactWrite([
            {
              kind: 'update',
              model: 'User',
              item: { PK: 'A', SK: '1', [tc.field]: tc.value },
              fields: [tc.field],
            },
          ]),
        (error) =>
          error instanceof TheorydbError &&
          error.code === 'ErrInvalidModel' &&
          error.message === tc.message,
      );
      assert.equal(ddb.sent.length, 0);
    });
  }
});

void test('TransactModelUpdate expectedVersion increments and conditions', async () => {
  const now = '2026-07-31T12:34:56.123456789Z';
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof TransactWriteItemsCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient, {
    now: () => now,
  }).register(User);

  await client.transactWrite([
    {
      kind: 'update',
      model: 'User',
      item: { PK: 'A', SK: '1', nickname: 'present' },
      fields: ['nickname'],
      expectedVersion: 3,
    },
  ]);

  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof TransactWriteItemsCommand);
  const update = cmd.input.TransactItems?.[0]?.Update;
  assert.equal(
    update?.UpdateExpression,
    'SET #u1 = :u1, #u2 = :u2 ADD #u3 :u3',
  );
  assert.equal(update?.ConditionExpression, '#c1 = :c1');
  assert.deepEqual(update?.ExpressionAttributeNames, {
    '#u1': 'updatedAt',
    '#u2': 'nickname',
    '#u3': 'version',
    '#c1': 'version',
  });
  assert.deepEqual(update?.ExpressionAttributeValues, {
    ':u1': { S: now },
    ':u2': { S: 'present' },
    ':u3': { N: '1' },
    ':c1': { N: '3' },
  });
});

void test('TransactModelUpdate expectedVersion composes a caller condition', async () => {
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof TransactWriteItemsCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient, {
    now: () => '2026-07-31T12:34:56.123456789Z',
  }).register(User);

  await client.transactWrite([
    {
      kind: 'update',
      model: 'User',
      item: { PK: 'A', SK: '1', nickname: 'present' },
      fields: ['nickname'],
      expectedVersion: 3,
      conditionExpression: '#c1 = :c1',
      expressionAttributeNames: { '#c1': 'alias' },
      expressionAttributeValues: { ':c1': { S: 'active' } },
    },
  ]);

  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof TransactWriteItemsCommand);
  const update = cmd.input.TransactItems?.[0]?.Update;
  assert.equal(
    update?.ConditionExpression,
    '(#c1 = :c1) AND (#caller1 = :caller1)',
    'colliding caller placeholders are renamed, not rejected',
  );
  assert.equal(update?.ExpressionAttributeNames?.['#c1'], 'version');
  assert.equal(update?.ExpressionAttributeNames?.['#caller1'], 'alias');
  assert.deepEqual(update?.ExpressionAttributeValues?.[':c1'], { N: '3' });
  assert.deepEqual(update?.ExpressionAttributeValues?.[':caller1'], {
    S: 'active',
  });
});

void test('TransactModelUpdate rejects expectedVersion without a version role', async () => {
  const ddb = new StubDdb(() => {
    throw new Error('should not send');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    NoVersionModel,
  );

  await assert.rejects(
    () =>
      client.transactWrite([
        {
          kind: 'update',
          model: 'NoVersionModel',
          item: { PK: 'A', SK: '1', label: 'x' },
          fields: ['label'],
          expectedVersion: 1,
        },
      ]),
    (error) =>
      error instanceof TheorydbError && error.code === 'ErrInvalidModel',
  );
  assert.equal(ddb.sent.length, 0);
});

void test('transaction updateFn marshals the key before callback', async () => {
  const ddb = new StubDdb(() => {
    throw new Error('malformed-key transaction should not send');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  let callbackRan = false;

  await assert.rejects(
    () =>
      client.transactWrite([
        {
          kind: 'update',
          model: 'User',
          key: { PK: 'A' },
          updateFn: (builder) => {
            callbackRan = true;
            builder.set('nickname', 'should-not-run');
          },
        },
      ]),
    (error) =>
      error instanceof TheorydbError &&
      error.code === 'ErrMissingPrimaryKey' &&
      error.message === 'Missing sort key: SK',
  );
  assert.equal(callbackRan, false);
  assert.equal(ddb.sent.length, 0);
});

void test('encrypted raw transaction error names both safe alternatives', async () => {
  const ddb = new StubDdb(() => {
    throw new Error('encrypted raw transaction should not send');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient, {
    encryption: createDeterministicEncryptionProvider('seed'),
  }).register(EncryptedUser);

  await assert.rejects(
    () =>
      client.transactWrite([
        {
          kind: 'update',
          model: 'EncryptedUser',
          key: { PK: 'A', SK: '1' },
          updateExpression: 'SET #s = :s',
          expressionAttributeNames: { '#s': 'secret' },
          expressionAttributeValues: { ':s': { S: 'plaintext' } },
        },
      ]),
    (error) =>
      error instanceof TheorydbError &&
      error.code === 'ErrInvalidModel' &&
      error.message ===
        'Encrypted transaction updates for model EncryptedUser must use updateFn or the model-based item + fields action',
  );
  assert.equal(ddb.sent.length, 0);
});

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof TransactWriteItemsCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateEvent,
  );

  await client.transactWrite([
    {
      kind: 'put',
      model: 'ReleaseStateEvent',
      item: { PK: 'RELEASE#service-a', SK: 'EVENT#1' },
    },
  ]);

  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof TransactWriteItemsCommand);
  const put = cmd.input.TransactItems?.[0]?.Put;
  assert.equal(put?.ConditionExpression, 'attribute_not_exists(#pk)');
  assert.deepEqual(put?.ExpressionAttributeNames, { '#pk': 'PK' });
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof TransactWriteItemsCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateActual,
  );

  await client.transactWrite([
    {
      kind: 'put',
      model: 'ReleaseStateActual',
      item: {
        PK: 'RELEASE#service-a',
        SK: 'ACTUAL',
        status: 'active',
        pinnedReleaseId: 'rel_001',
      },
    },
  ]);

  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof TransactWriteItemsCommand);
  const put = cmd.input.TransactItems?.[0]?.Put;
  assert.equal(put?.ConditionExpression, 'attribute_not_exists(#pk)');
  assert.deepEqual(put?.ExpressionAttributeNames, { '#pk': 'PK' });
}

{
  const tce = new TransactionCanceledException({
    $metadata: {},
    message: 'x',
    CancellationReasons: [{ Code: 'ConditionalCheckFailed', Message: 'x' }],
  });
  const ddb = new StubDdb(() => {
    throw tce;
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateActual,
  );

  await assert.rejects(
    () =>
      client.transactWrite([
        {
          kind: 'put',
          model: 'ReleaseStateActual',
          item: {
            PK: 'RELEASE#service-a',
            SK: 'ACTUAL',
            status: 'active',
            pinnedReleaseId: 'rel_002',
          },
        },
      ]),
    (e) => e instanceof TheorydbError && e.code === 'ErrConditionFailed',
  );
  assert.equal(ddb.sent.length, 1);
  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof TransactWriteItemsCommand);
  const put = cmd.input.TransactItems?.[0]?.Put;
  assert.equal(put?.ConditionExpression, 'attribute_not_exists(#pk)');
  assert.deepEqual(put?.ExpressionAttributeNames, { '#pk': 'PK' });
}

{
  const ddb = new StubDdb(() => {
    throw new Error('write_once transaction mutation should not send');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateEvent,
  );

  await assert.rejects(
    () =>
      client.transactWrite([
        {
          kind: 'update',
          model: 'ReleaseStateEvent',
          key: { PK: 'RELEASE#service-a', SK: 'EVENT#1' },
          updateExpression: 'SET #e = :e',
          expressionAttributeNames: { '#e': 'eventType' },
          expressionAttributeValues: { ':e': { S: 'mutated' } },
        },
      ]),
    (e) => e instanceof TheorydbError && e.code === 'ErrImmutableModelMutation',
  );
  await assert.rejects(
    () =>
      client.transactWrite([
        {
          kind: 'delete',
          model: 'ReleaseStateEvent',
          key: { PK: 'RELEASE#service-a', SK: 'EVENT#1' },
        },
      ]),
    (e) => e instanceof TheorydbError && e.code === 'ErrImmutableModelMutation',
  );
  assert.equal(ddb.sent.length, 0);
}

{
  const ddb = new StubDdb(() => {
    throw new Error('protected transaction update should not send');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateActual,
  );

  await assert.rejects(
    () =>
      client.transactWrite([
        {
          kind: 'update',
          model: 'ReleaseStateActual',
          key: { PK: 'RELEASE#service-a', SK: 'ACTUAL' },
          updateExpression: 'SET #p = :p',
          expressionAttributeNames: { '#p': 'pinnedReleaseId' },
          expressionAttributeValues: { ':p': { S: 'rel_002' } },
        },
      ]),
    (e) => e instanceof TheorydbError && e.code === 'ErrProtectedFieldMutation',
  );
  await assert.rejects(
    () =>
      client.transactWrite([
        {
          kind: 'update',
          model: 'ReleaseStateActual',
          key: { PK: 'RELEASE#service-a', SK: 'ACTUAL' },
          updateFn: (u) => {
            u.set('pinnedReleaseId', 'rel_002');
          },
        },
      ]),
    (e) => e instanceof TheorydbError && e.code === 'ErrProtectedFieldMutation',
  );
  assert.equal(ddb.sent.length, 0);
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof TransactWriteItemsCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient, {
    encryption: createDeterministicEncryptionProvider('seed'),
  }).register(EncryptedUser);

  await assert.rejects(
    () =>
      client.transactWrite([
        {
          kind: 'update',
          model: 'EncryptedUser',
          key: { PK: 'A', SK: '1' },
          updateExpression: 'SET #s = :s',
          expressionAttributeNames: { '#s': 'secret' },
          expressionAttributeValues: { ':s': { S: 'plaintext' } },
        },
      ]),
    (e) =>
      e instanceof TheorydbError &&
      e.code === 'ErrInvalidModel' &&
      e.message.includes('must use updateFn'),
  );
  assert.equal(ddb.sent.length, 0);
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof TransactWriteItemsCommand) return {};
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient, {
    encryption: createDeterministicEncryptionProvider('seed'),
  }).register(EncryptedUser);

  await client.transactWrite([
    {
      kind: 'update',
      model: 'EncryptedUser',
      key: { PK: 'A', SK: '1' },
      updateFn: (u) => {
        u.set('secret', 'cipher-me');
      },
    },
  ]);

  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof TransactWriteItemsCommand);
  const update = cmd.input.TransactItems?.[0]?.Update;
  assert.equal(update?.UpdateExpression, 'SET #u1 = :u1');
  assert.deepEqual(update?.ExpressionAttributeNames, { '#u1': 'secret' });
  const encrypted = update?.ExpressionAttributeValues?.[':u1'];
  assert.ok(encrypted && 'M' in encrypted);
  assert.ok(encrypted.M?.ct);
  assert.ok(encrypted.M?.nonce);
  assert.ok(encrypted.M?.edk);
}

{
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof QueryCommand) return { Items: [] };
    throw new Error('unexpected');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  const qb = client.query('User');
  const page = await qb.partitionKey('A').page();
  assert.deepEqual(page.items, []);
}

{
  const ddb = new StubDdb(() => ({}));
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    User,
  );
  await assert.rejects(
    () =>
      client.transactWrite([
        { kind: 'wat', model: 'User' } as unknown as TransactAction,
      ]),
    (e) => e instanceof TheorydbError && e.code === 'ErrInvalidOperator',
  );
}

{
  const ddb = new StubDdb(() => ({}));
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient);
  await assert.rejects(
    () => client.create('Nope', {}),
    (e) => e instanceof TheorydbError && e.code === 'ErrInvalidModel',
  );
}

// transactWrite put actions must stamp lifecycle fields from the client's
// injected clock, the same clock every other write path already uses. Before
// this was fixed they used a wall clock, so a client with an injected clock got
// one timestamp from create/save/batchWrite and another from transactWrite.
void test('transactWrite put stamps lifecycle fields from the injected clock', async () => {
  const fixedClock = '2026-02-03T04:05:06.789000000Z';
  const ddb = new StubDdb(() => ({}));
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient, {
    now: () => fixedClock,
  }).register(User);

  await client.transactWrite([
    { kind: 'put', model: 'User', item: { PK: 'A', SK: '1' } },
  ]);

  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof TransactWriteItemsCommand);
  const item = cmd.input.TransactItems?.[0]?.Put?.Item;
  assert.equal(item?.createdAt?.S, fixedClock);
  assert.equal(item?.updatedAt?.S, fixedClock);
});

// One shared clock source: create and transactWrite put stamp the same payload.
void test('create and transactWrite put share one clock source', async () => {
  const fixedClock = '2026-02-03T04:05:06.789000000Z';

  const createDdb = new StubDdb(() => ({}));
  const createClient = new TheorydbClient(
    createDdb as unknown as DynamoDBClient,
    { now: () => fixedClock },
  ).register(User);
  await createClient.create('User', { PK: 'A', SK: '1' });
  const createCmd = createDdb.sent[0];
  assert.ok(createCmd instanceof PutItemCommand);

  const transactDdb = new StubDdb(() => ({}));
  const transactClient = new TheorydbClient(
    transactDdb as unknown as DynamoDBClient,
    { now: () => fixedClock },
  ).register(User);
  await transactClient.transactWrite([
    { kind: 'put', model: 'User', item: { PK: 'A', SK: '1' } },
  ]);
  const transactCmd = transactDdb.sent[0];
  assert.ok(transactCmd instanceof TransactWriteItemsCommand);

  assert.deepEqual(
    transactCmd.input.TransactItems?.[0]?.Put?.Item,
    createCmd.input.Item,
  );
});

const EncryptedLifecycleUser = defineModel({
  name: 'EncryptedLifecycleUser',
  table: { name: 'users_contract' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'createdAt', type: 'S', roles: ['created_at'] },
    { attribute: 'updatedAt', type: 'S', roles: ['updated_at'] },
    { attribute: 'secret', type: 'S', encryption: { v: 1 } },
  ],
});

// The encrypted transactWrite put path takes the same injected clock.
void test('encrypted transactWrite put takes the injected clock', async () => {
  const fixedClock = '2026-02-03T04:05:06.789000000Z';
  const ddb = new StubDdb(() => ({}));
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient, {
    now: () => fixedClock,
  })
    .withEncryption(createDeterministicEncryptionProvider('clock-seed'))
    .register(EncryptedLifecycleUser);

  await client.transactWrite([
    {
      kind: 'put',
      model: 'EncryptedLifecycleUser',
      item: { PK: 'A', SK: '1', secret: 'classified' },
    },
  ]);

  const cmd = ddb.sent[0];
  assert.ok(cmd instanceof TransactWriteItemsCommand);
  const item = cmd.input.TransactItems?.[0]?.Put?.Item;
  assert.equal(item?.createdAt?.S, fixedClock);
  assert.equal(item?.updatedAt?.S, fixedClock);
});

// The client honors `redactItemImages` on its own error mapping. With the option
// unset the retained cause is the original exception (unchanged behavior); with
// it set the cause is a copy with the item image removed.
void test('client redactItemImages strips item images from the retained cause', async () => {
  const makeException = () =>
    new TransactionCanceledException({
      $metadata: {},
      message: 'transaction canceled',
      CancellationReasons: [
        {
          Code: 'ConditionalCheckFailed',
          Message: 'loser',
          Item: { secret: { S: 'top-secret-value' } },
        },
      ] as never,
    });

  const captureCause = async (opts: {
    redactItemImages?: boolean;
  }): Promise<unknown> => {
    const ddb = new StubDdb(() => {
      throw makeException();
    });
    const client = new TheorydbClient(
      ddb as unknown as DynamoDBClient,
      opts,
    ).register(User);
    try {
      await client.transactWrite([
        { kind: 'put', model: 'User', item: { PK: 'A', SK: '1' } },
      ]);
      assert.fail('the transactWrite must surface the cancellation');
    } catch (err) {
      assert.ok(err instanceof TheorydbError);
      return (err as { cause?: unknown }).cause;
    }
  };

  const defaultCause = await captureCause({});
  assert.ok(JSON.stringify(defaultCause).includes('top-secret-value'));

  const redactedCause = await captureCause({ redactItemImages: true });
  assert.ok(!JSON.stringify(redactedCause).includes('top-secret-value'));
  assert.ok(redactedCause instanceof TransactionCanceledException);
});

// Redaction is client configuration, so every supported derivation must carry
// it. `withLambdaTimeout` always derives through `withSendOptions`, which makes
// this inheritance load-bearing for Lambda handlers.
void test('derived clients inherit redactItemImages', async () => {
  const makeException = () =>
    new TransactionCanceledException({
      $metadata: {},
      message: 'transaction canceled',
      CancellationReasons: [
        {
          Code: 'ConditionalCheckFailed',
          Message: 'loser',
          Item: { secret: { S: 'top-secret-value' } },
        },
      ] as never,
    });

  const captureCause = async (client: TheorydbClient): Promise<unknown> => {
    try {
      await client.transactWrite([
        { kind: 'put', model: 'User', item: { PK: 'A', SK: '1' } },
      ]);
      assert.fail('the transactWrite must surface the cancellation');
    } catch (err) {
      assert.ok(err instanceof TheorydbError);
      return (err as { cause?: unknown }).cause;
    }
  };

  const throwingDdb = () =>
    new StubDdb(() => {
      throw makeException();
    }) as unknown as DynamoDBClient;

  const redacted = new TheorydbClient(throwingDdb(), {
    redactItemImages: true,
  }).register(User);
  const redactedDerivations: Array<[string, TheorydbClient]> = [
    ['withSendOptions', redacted.withSendOptions({})],
    ['withDynamoDBClient', redacted.withDynamoDBClient(throwingDdb())],
    ['fork', redacted.fork().register(User)],
  ];
  for (const [name, derived] of redactedDerivations) {
    const cause = await captureCause(derived);
    assert.ok(
      cause instanceof TransactionCanceledException,
      `${name}: the derived client must still map the SDK exception`,
    );
    assert.ok(
      !JSON.stringify(cause).includes('top-secret-value'),
      `${name}: derived client lost redactItemImages and leaked the item image`,
    );
  }

  // The option stays off by default, including through every derivation.
  const plain = new TheorydbClient(throwingDdb()).register(User);
  const plainDerivations: Array<[string, TheorydbClient]> = [
    ['withSendOptions', plain.withSendOptions({})],
    ['withDynamoDBClient', plain.withDynamoDBClient(throwingDdb())],
    ['fork', plain.fork().register(User)],
  ];
  for (const [name, derived] of plainDerivations) {
    const cause = await captureCause(derived);
    assert.ok(
      JSON.stringify(cause).includes('top-secret-value'),
      `${name}: the retained cause must stay unchanged when redaction is not enabled`,
    );
  }
});

void test('raw transaction update does not treat keyword-shaped placeholders as sections', async () => {
  const ddb = new StubDdb((cmd) => {
    if (cmd instanceof TransactWriteItemsCommand) return {};
    throw new Error('unexpected command');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ReleaseStateActual,
  );

  // `#SET` is a legal expression-attribute placeholder. It must stay inside
  // the SET clause body so the protected `#p` mapping is still checked.
  await assert.rejects(
    () =>
      client.transactWrite([
        {
          kind: 'update',
          model: 'ReleaseStateActual',
          key: { PK: 'RELEASE#service-a', SK: 'ACTUAL' },
          updateExpression: 'SET #SET = :v, #p = :p',
          expressionAttributeNames: {
            '#SET': 'status',
            '#p': 'pinnedReleaseId',
          },
          expressionAttributeValues: {
            ':v': { S: 'active' },
            ':p': { S: 'rel_002' },
          },
        },
      ]),
    (e) => e instanceof TheorydbError && e.code === 'ErrProtectedFieldMutation',
  );

  // A keyword-shaped name that does not map to a protected attribute passes.
  await client.transactWrite([
    {
      kind: 'update',
      model: 'ReleaseStateActual',
      key: { PK: 'RELEASE#service-a', SK: 'ACTUAL' },
      updateExpression: 'SET #SET = :v',
      expressionAttributeNames: { '#SET': 'status' },
      expressionAttributeValues: { ':v': { S: 'active' } },
    },
  ]);
});

const ProtectedCounter = defineModel({
  name: 'ProtectedCounter',
  table: { name: 'protected_counter_contract' },
  keys: {
    partition: { attribute: 'PK', type: 'S' },
    sort: { attribute: 'SK', type: 'S' },
  },
  write_policy: {
    mode: 'mutable',
    protected_attributes: ['pinnedFloor'],
  },
  attributes: [
    { attribute: 'PK', type: 'S', roles: ['pk'] },
    { attribute: 'SK', type: 'S', roles: ['sk'] },
    { attribute: 'counter', type: 'N', optional: true },
    { attribute: 'pinnedFloor', type: 'N', optional: true },
  ],
});

{
  // Scan row 10 (commit:dc672aff): the atomic primitives are generic writes, so
  // a protected attribute must not move through increment or advance — the
  // client's mode check alone left that path open.
  const ddb = new StubDdb(() => {
    throw new Error('protected atomic write should not send');
  });
  const client = new TheorydbClient(ddb as unknown as DynamoDBClient).register(
    ProtectedCounter,
  );

  await assert.rejects(
    client.increment('ProtectedCounter', { PK: 'A', SK: 'B' }, 'pinnedFloor'),
    (e) => e instanceof TheorydbError && e.code === 'ErrProtectedFieldMutation',
  );
  await assert.rejects(
    client.advance('ProtectedCounter', { PK: 'A', SK: 'B' }, 'pinnedFloor', 5),
    (e) => e instanceof TheorydbError && e.code === 'ErrProtectedFieldMutation',
  );
  assert.equal(
    ddb.sent.length,
    0,
    'a refused atomic write must not reach DynamoDB',
  );

  // The ordinary control: an unprotected numeric attribute on the same model is
  // still writable, so the refusal is scoped to the declared policy.
  const allowed = new StubDdb(() => ({
    Attributes: { counter: { N: '1' } },
  }));
  const permissive = new TheorydbClient(
    allowed as unknown as DynamoDBClient,
  ).register(ProtectedCounter);
  const written = await permissive.increment(
    'ProtectedCounter',
    { PK: 'A', SK: 'B' },
    'counter',
    1,
  );
  assert.equal(written, 1);
}
