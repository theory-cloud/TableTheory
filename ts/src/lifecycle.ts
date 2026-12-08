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
  entries: CreationTimeEntry[];
};

/**
 * One distinct key of a group, and every put that names it.
 *
 * Two puts on one key are two writes of one item, which `TransactWriteItems`
 * rejects on its own, and `BatchGetItem` refuses duplicate keys: asking for the
 * key once lets the transaction reach the write that owns that rejection, and
 * the one answer serves every put that names the key.
 */
type CreationTimeEntry = {
  key: Record<string, AttributeValue>;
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
      group = { attribute, entries: [] };
      groups.set(groupKey, group);
    }
    const key = marshalKey(request.model, request.item);
    const identity = renderedKey(key, Object.keys(key).sort());
    const existing =
      identity === undefined
        ? undefined
        : group.entries.find(
            (entry) =>
              renderedKey(entry.key, Object.keys(entry.key).sort()) ===
              identity,
          );
    if (existing !== undefined) {
      existing.items.push(request.item);
      continue;
    }
    group.entries.push({ key, items: [request.item] });
  }

  if (groups.size === 0) return;

  // Nothing is sent past a spent deadline: the reads are inside the caller's
  // deadline, so an already-aborted execute context fails here.
  throwIfAborted(sendOptions);

  for (const [groupKey, group] of groups) {
    const tableName = groupKey.slice(0, groupKey.indexOf('\u0000'));
    for (
      let start = 0;
      start < group.entries.length;
      start += BATCH_GET_MAX_KEYS
    ) {
      const chunk = group.entries.slice(start, start + BATCH_GET_MAX_KEYS);
      await readCreationTimeChunk(
        ddb,
        tableName,
        group.attribute,
        chunk,
        sendOptions,
      );
    }
  }
}

async function readCreationTimeChunk(
  ddb: DynamoDBClient,
  tableName: string,
  attribute: string,
  entries: CreationTimeEntry[],
  sendOptions?: SendOptions,
): Promise<void> {
  const keyNames = Object.keys(entries[0]?.key ?? {}).sort();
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

  let pending = entries.map((entry) => entry.key);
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
      const identity = renderedKey(item, keyNames);
      if (identity === undefined) continue;
      for (const entry of entries) {
        if (renderedKey(entry.key, keyNames) !== identity) continue;
        for (const item of entry.items) item[attribute] = stored.S;
      }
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
    // The wait between attempts is inside the caller's deadline too: an abort
    // during it must settle the write at once, without the rest of the backoff
    // and without another request.
    await waitUnlessAborted(100 * 2 ** attempt, sendOptions);
  }
}

/** Sleep for ms, or reject as soon as the caller's signal aborts. */
async function waitUnlessAborted(
  ms: number,
  sendOptions?: SendOptions,
): Promise<void> {
  const signal = sendOptions?.abortSignal;
  if (signal === undefined) {
    await sleep(ms);
    return;
  }
  if (signal.aborted) throw abortReason(signal);

  await new Promise<void>((resolve, reject) => {
    const timer = setTimeout(() => {
      signal.removeEventListener('abort', onAbort);
      resolve();
    }, ms);
    const onAbort = (): void => {
      clearTimeout(timer);
      reject(abortReason(signal));
    };
    signal.addEventListener('abort', onAbort, { once: true });
  });
}

/** The reason a caller's signal carries, as the Error it is thrown as. */
function abortReason(signal: AbortSignal): Error {
  const reason: unknown = signal.reason;
  if (reason instanceof Error) return reason;
  return new Error(typeof reason === 'string' ? reason : 'Request aborted');
}

/** Fail the write when the caller's execute context has already ended. */
function throwIfAborted(sendOptions?: SendOptions): void {
  const signal = sendOptions?.abortSignal;
  if (signal?.aborted !== true) return;
  throw signal.reason ?? new Error('Request aborted');
}

/**
 * Identify an item by the values of its key attributes, so a response item can
 * be matched to every request key that names it.
 *
 * The identity is the value, not the spelling of it: DynamoDB stores Number
 * attribute values in a canonical form and echoes that form back, so a key this
 * runtime rendered as `1e+21` answers for the item stored as
 * `1000000000000000000000`. Comparing the raw text would let a response item
 * match nothing, and the creation time the item does store would be silently
 * replaced by the write clock. Strings and binary values are compared exactly.
 *
 * `undefined` means the item cannot be identified by these names.
 */
function renderedKey(
  attrs: Record<string, AttributeValue>,
  keyNames: readonly string[],
): string | undefined {
  if (keyNames.length === 0) return undefined;
  const parts: string[] = [];
  for (const name of keyNames) {
    const value = attrs[name];
    if (value === undefined) return undefined;
    const part = renderedAttribute(value);
    if (part === undefined) return undefined;
    // The value is length-prefixed in UTF-16 code units, so a delimiter that
    // occurs inside a key *value* cannot make two distinct items share an
    // identity. Without the prefix, a string key holding the separator and the
    // next component's framing renders another key's identity, and the second
    // item is written with the first item's stored creation time.
    parts.push(`${name}=${part.length}:${part}`);
  }
  return parts.join('\u0000');
}

/** Render one attribute value so two equal keys share a form. */
function renderedAttribute(value: AttributeValue): string | undefined {
  if ('S' in value) return `S:${value.S ?? ''}`;
  if ('N' in value) {
    const canonical = canonicalNumberText(value.N ?? '');
    // A number this runtime cannot read is matched by its exact text: it can
    // only answer for a response that spells it the same way.
    return `N:${canonical ?? value.N ?? ''}`;
  }
  if ('B' in value) return `B:${String(value.B ?? '')}`;
  // Anything else — a list, a map, a set — is not a key value.
  return undefined;
}

/**
 * Render a Number attribute value in the one form every spelling of it shares.
 *
 * `3`, `3.0` and `03.00` render alike, `0.50` and `5E-1` render alike, and
 * `1e+21` renders like `1000000000000000000000`. The form is the digits of the
 * number without leading or trailing zeros, followed by the decimal exponent, so
 * it is exact — no `Number` rounding — and it admits no two spellings of one
 * value. `undefined` means the text is not a number this runtime can read.
 */
function canonicalNumberText(text: string): string | undefined {
  let trimmed = text.trim();
  if (trimmed === '') return undefined;

  let negative = false;
  if (trimmed.startsWith('+') || trimmed.startsWith('-')) {
    negative = trimmed.startsWith('-');
    trimmed = trimmed.slice(1);
  }

  let mantissa = trimmed;
  let exponent = 0;
  const markerIndex = mantissa.search(/[eE]/);
  if (markerIndex >= 0) {
    const parsed = Number(mantissa.slice(markerIndex + 1));
    if (!Number.isInteger(parsed)) return undefined;
    exponent = parsed;
    mantissa = mantissa.slice(0, markerIndex);
  }

  const dot = mantissa.indexOf('.');
  const integerPart = dot < 0 ? mantissa : mantissa.slice(0, dot);
  const fractionPart = dot < 0 ? '' : mantissa.slice(dot + 1);
  if (integerPart === '' && fractionPart === '') return undefined;

  const digits = `${integerPart}${fractionPart}`;
  if (!/^\d+$/.test(digits)) return undefined;
  exponent -= fractionPart.length;

  const withoutLeadingZeros = digits.replace(/^0+/, '');
  if (withoutLeadingZeros === '') {
    // Every spelling of zero is the same number, signed or not.
    return '0';
  }
  const withoutTrailingZeros = withoutLeadingZeros.replace(/0+$/, '');
  exponent += withoutLeadingZeros.length - withoutTrailingZeros.length;

  return `${negative ? '-' : ''}${withoutTrailingZeros}e${exponent}`;
}
