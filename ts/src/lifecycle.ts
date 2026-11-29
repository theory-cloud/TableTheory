import {
  GetItemCommand,
  type AttributeValue,
  type DynamoDBClient,
} from '@aws-sdk/client-dynamodb';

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
