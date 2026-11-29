import {
  BatchGetItemCommand,
  GetItemCommand,
  type AttributeValue,
  type DynamoDBClient,
} from '@aws-sdk/client-dynamodb';

import { sleep } from './batch.js';
import { TheorydbError } from './errors.js';
import { marshalKey } from './marshal.js';
import type { Model } from './model.js';
import type { SendOptions } from './send-options.js';

/**
 * Give a managed write the creation time the item already stores.
 *
 * Set-once is a property of the write, not of the value the caller holds: a
 * value that carries a creation time carries that item's creation time (the
 * contract keeps a caller-supplied value verbatim), and a value that carries
 * none asks the item instead of inventing one. Only a write the item does not
 * answer for — the write that creates it — takes this write's clock. Identity,
 * equality and hashing of model values play no part, so a copy, a reload, a
 * literal or a value this runtime never saw all behave the same way.
 *
 * Every put path calls this before it writes — `create`, `save`, `batchWrite`
 * and `transactWrite` — which is what makes the guarantee hold for all of them
 * rather than for the path that happened to be tested. The caller's value is
 * updated in place, so `marshalPutItem` stores the resolved creation time and
 * `applyLifecycleAttributes` reports it back afterwards.
 *
 * A managed write whose stored creation time cannot be read fails instead of
 * inventing one: refusing the write keeps the item's creation time intact,
 * while guessing would move it.
 *
 * Everything language-neutral about this rule lives in
 * `contract-tests/serialization/lifecycle-timestamps.yml`; this module is the
 * TypeScript side of it.
 */
export async function resolveStoredCreatedAt(
  ddb: DynamoDBClient,
  model: Model,
  item: Record<string, unknown>,
  sendOptions?: SendOptions,
): Promise<void> {
  const attribute = model.roles.createdAt;
  if (attribute === undefined || attribute === '') return;

  const carried = item[attribute];
  if (typeof carried === 'string' && carried !== '') {
    // The value supplies its own creation time, and the contract stores it
    // verbatim.
    return;
  }

  const cmd = new GetItemCommand({
    TableName: model.tableName,
    Key: marshalKey(model, item),
    ConsistentRead: true,
    ProjectionExpression: '#created_at',
    ExpressionAttributeNames: { '#created_at': attribute },
  });

  let stored: AttributeValue | undefined;
  try {
    const resp = await ddb.send(cmd, sendOptions);
    stored = resp.Item?.[attribute];
  } catch (err) {
    if (isMissingTable(err)) {
      // Nothing stored yet, and a table the read cannot see is reported by the
      // write that needs it rather than by the resolution.
      return;
    }
    throw err;
  }

  if (stored === undefined || !('S' in stored)) return;
  if (stored.S === undefined || stored.S === '') return;

  item[attribute] = stored.S;
}

/** A read of a table that does not exist leaves the write to report it. */
function isMissingTable(err: unknown): boolean {
  return (
    typeof err === 'object' &&
    err !== null &&
    'name' in err &&
    (err as { name?: unknown }).name === 'ResourceNotFoundException'
  );
}

/** One transactional put whose write carries no creation time of its own. */
export type CreationTimeRequest = {
  model: Model;
  item: Record<string, unknown>;
};

/** DynamoDB's limit on the keys in one `BatchGetItem`. */
const BATCH_GET_MAX_KEYS = 100;

/** How many times a chunk whose keys came back unprocessed is retried. */
const BATCH_GET_MAX_ATTEMPTS = 4;

/** One table's pending reads for one creation-time attribute. */
type CreationTimeGroup = {
  attribute: string;
  keys: Array<Record<string, AttributeValue>>;
  items: Array<Record<string, unknown>>;
};

/**
 * Give every transactional put in this transaction the creation time the item it
 * targets already stores, reading them together.
 *
 * A put that carries no creation time keeps the one the item stores, which is one
 * read per put. A transaction can hold 100 puts, so the reads are collected and
 * issued as `BatchGetItem` requests — 100 keys each, with unprocessed keys retried
 * — instead of one `GetItem` per put: a 54-put transaction costs one round trip
 * before `TransactWriteItems`, not 54.
 *
 * The caller's send options, including the abort signal that carries an execute
 * deadline, reach the reads: a signal that has already fired fails the write
 * before any request leaves the process, and one that fires mid-read stops the
 * reads rather than letting them run on into the commit's time.
 */
export async function resolveStoredCreatedAtBatch(
  ddb: DynamoDBClient,
  requests: readonly CreationTimeRequest[],
  sendOptions?: SendOptions,
): Promise<void> {
  const groups = new Map<string, CreationTimeGroup>();

  for (const request of requests) {
    const attribute = request.model.roles.createdAt;
    if (attribute === undefined || attribute === '') continue;

    const carried = request.item[attribute];
    if (typeof carried === 'string' && carried !== '') {
      // The value supplies its own creation time, and the contract stores it
      // verbatim: there is nothing to read.
      continue;
    }

    const groupKey = `${request.model.tableName}\u0000${attribute}`;
    let group = groups.get(groupKey);
    if (group === undefined) {
      group = { attribute, keys: [], items: [] };
      groups.set(groupKey, group);
    }
    group.keys.push(marshalKey(request.model, request.item));
    group.items.push(request.item);
  }

  if (groups.size === 0) return;

  // Nothing is sent past a spent deadline: the reads are inside the caller's
  // deadline, so an already-aborted execute context fails here.
  throwIfAborted(sendOptions);

  for (const [groupKey, group] of groups) {
    const tableName = groupKey.slice(0, groupKey.indexOf('\u0000'));
    for (
      let start = 0;
      start < group.keys.length;
      start += BATCH_GET_MAX_KEYS
    ) {
      const chunkKeys = group.keys.slice(start, start + BATCH_GET_MAX_KEYS);
      const chunkItems = group.items.slice(start, start + BATCH_GET_MAX_KEYS);
      await readCreationTimeChunk(
        ddb,
        tableName,
        group.attribute,
        chunkKeys,
        chunkItems,
        sendOptions,
      );
    }
  }
}

async function readCreationTimeChunk(
  ddb: DynamoDBClient,
  tableName: string,
  attribute: string,
  keys: Array<Record<string, AttributeValue>>,
  items: Array<Record<string, unknown>>,
  sendOptions?: SendOptions,
): Promise<void> {
  const keyNames = Object.keys(keys[0] ?? {}).sort();
  const expressionAttributeNames: Record<string, string> = {
    '#created_at': attribute,
  };
  keyNames.forEach((name, index) => {
    expressionAttributeNames[`#key${index}`] = name;
  });
  const projection = [
    '#created_at',
    ...keyNames.map((_, index) => `#key${index}`),
  ].join(', ');

  let pending = keys;
  for (let attempt = 0; ; attempt += 1) {
    throwIfAborted(sendOptions);

    let response;
    try {
      response = await ddb.send(
        new BatchGetItemCommand({
          RequestItems: {
            [tableName]: {
              Keys: pending,
              // A transactional put must see the creation time the previous write
              // stored: an eventually consistent read could miss a value written a
              // moment ago and let the write stamp a fresh one.
              ConsistentRead: true,
              ProjectionExpression: projection,
              ExpressionAttributeNames: expressionAttributeNames,
            },
          },
        }),
        sendOptions,
      );
    } catch (err) {
      if (isMissingTable(err)) return;
      throw err;
    }

    for (const item of response.Responses?.[tableName] ?? []) {
      const stored = item[attribute];
      if (
        stored === undefined ||
        !('S' in stored) ||
        stored.S === undefined ||
        stored.S === ''
      ) {
        continue;
      }
      const index = keys.findIndex((key) => sameKey(key, item, keyNames));
      if (index < 0) continue;
      items[index]![attribute] = stored.S;
    }

    // A deadline that passed while this read was in flight stops the reads here:
    // the transaction must not go on to commit with no time left for it.
    throwIfAborted(sendOptions);

    const unprocessed = response.UnprocessedKeys?.[tableName]?.Keys ?? [];
    if (unprocessed.length === 0) return;
    if (attempt >= BATCH_GET_MAX_ATTEMPTS) {
      throw new TheorydbError(
        'ErrTransactionFailed',
        `Failed to resolve the stored creation time for ${attribute}: batch get exhausted retries with ${unprocessed.length} unprocessed keys`,
      );
    }

    pending = unprocessed;
    await sleep(100 * 2 ** attempt);
  }
}

/** Fail the write when the caller's execute context has already ended. */
function throwIfAborted(sendOptions?: SendOptions): void {
  const signal = sendOptions?.abortSignal;
  if (signal?.aborted !== true) return;
  throw signal.reason ?? new Error('Request aborted');
}

/** Whether a response item is the item a request key asked for. */
function sameKey(
  key: Record<string, AttributeValue>,
  item: Record<string, AttributeValue>,
  keyNames: readonly string[],
): boolean {
  return keyNames.every((name) => {
    const left = key[name];
    const right = item[name];
    if (left === undefined || right === undefined) return false;
    return renderedAttribute(left) === renderedAttribute(right);
  });
}

/** Render one attribute value so two equal keys share a form. */
function renderedAttribute(value: AttributeValue): string {
  if ('S' in value) return `S:${value.S ?? ''}`;
  if ('N' in value) return `N:${value.N ?? ''}`;
  if ('B' in value) return `B:${String(value.B ?? '')}`;
  return JSON.stringify(value);
}
