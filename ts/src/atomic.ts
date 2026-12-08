import {
  GetItemCommand,
  type AttributeValue,
  type DynamoDBClient,
  UpdateItemCommand,
} from '@aws-sdk/client-dynamodb';

import { mapDynamoError } from './dynamo-error.js';
import { hasTheorydbErrorCode, TheorydbError } from './errors.js';
import { marshalKey } from './marshal.js';
import type { AttributeSchema, Model } from './model.js';
import type { SendOptions } from './send-options.js';
import { assertProtectedFieldsCanMutate } from './write-policy.js';

/**
 * The outcome of one [`advanceAttribute`] call.
 *
 * `advanced` is false when the attribute already held a value at least as high
 * as the proposed one. That is a report, not a failure: a retention floor can be
 * advanced from any number of concurrent writers and never moves backwards.
 */
export interface AdvanceResult {
  advanced: boolean;
  value: number;
}

const attributeRef = '#atomic_attribute';
const operandRef = ':atomic_operand';

/** The resolved table, key and attribute one primitive operates on. */
interface AtomicTarget {
  tableName: string;
  attribute: string;
  key: Record<string, AttributeValue>;
}

/**
 * Resolve the model, key and attribute one atomic primitive operates on.
 *
 * The attribute is validated against the model before the request is built, so
 * a typo is an error instead of a new attribute silently appearing in the item,
 * and an attribute the primitive must never rewrite — a key, the optimistic-lock
 * version, a managed lifecycle timestamp, the TTL or an encrypted field — is
 * refused rather than corrupted.
 */
export function resolveAtomicTarget(
  model: Model,
  key: Record<string, unknown>,
  attribute: string,
): AtomicTarget {
  const schema = model.attributes.get(attribute);
  if (!schema) {
    throw new TheorydbError(
      'ErrInvalidModel',
      `Unknown attribute for model ${model.name}: ${attribute}`,
    );
  }

  if (attribute === model.roles.pk || attribute === model.roles.sk) {
    throw new TheorydbError(
      'ErrInvalidModel',
      `${attribute} is part of the primary key`,
    );
  }
  if (attribute === model.roles.version) {
    throw new TheorydbError(
      'ErrInvalidModel',
      `${attribute} is the optimistic-lock version field`,
    );
  }
  if (
    attribute === model.roles.createdAt ||
    attribute === model.roles.updatedAt
  ) {
    throw new TheorydbError(
      'ErrInvalidModel',
      `${attribute} is a managed lifecycle timestamp`,
    );
  }
  if (attribute === model.roles.ttl) {
    throw new TheorydbError(
      'ErrInvalidModel',
      `${attribute} is the TTL attribute`,
    );
  }
  if (schema.encryption !== undefined) {
    throw new TheorydbError(
      'ErrInvalidModel',
      `${attribute} is an encrypted field`,
    );
  }
  assertNumericAttribute(schema);

  // The primitives are generic high-level write APIs, so the model's declared
  // mutation policy applies to them exactly as it applies to the query,
  // transaction and batch writers: a protected attribute never changes through a
  // generic mutation, which is why the resolved attribute is checked here rather
  // than only at the client's entry points.
  assertProtectedFieldsCanMutate(model, [attribute]);

  return {
    tableName: model.tableName,
    attribute,
    key: marshalKey(model, key),
  };
}

/**
 * Refuse an operand that is not an integer before the request is built.
 *
 * ADD and the floor comparison are defined on numbers, so a fractional operand is
 * a perfectly type-valid `number` that would perform a durable write and only
 * then be refused when the result is read back as an integer. That is a reported
 * failure with a landed write, and a retry double-applies it. Go refuses by type
 * (`int64`) and Python refuses before the request, so this is the TypeScript side
 * of the same rule: the operand is checked, and nothing is sent.
 */
function assertIntegerOperand(
  operand: number,
  label: string,
  primitive: string,
  attribute: string,
): void {
  if (!Number.isInteger(operand)) {
    throw new TheorydbError(
      'ErrInvalidModel',
      `${primitive} ${attribute}: ${label} must be an integer, got ${String(operand)}`,
    );
  }
}

function assertNumericAttribute(schema: AttributeSchema): void {
  if (schema.type !== 'N') {
    throw new TheorydbError(
      'ErrInvalidModel',
      `${schema.attribute} must be a numeric attribute, found ${schema.type}`,
    );
  }
}

/**
 * Atomically add `by` to `attribute` and return the value the write produced.
 *
 * One `UpdateItem` with `ADD` and `ReturnValues: UPDATED_NEW`: DynamoDB performs
 * the addition, so there is no read-modify-write and concurrent increments
 * cannot lose each other. An absent attribute is a counter at zero, so the first
 * increment of a fresh item yields `by`; the item need not exist.
 */
export async function incrementAttribute(
  ddb: DynamoDBClient,
  sendOptions: SendOptions | undefined,
  model: Model,
  key: Record<string, unknown>,
  attribute: string,
  by: number,
): Promise<number> {
  const target = resolveAtomicTarget(model, key, attribute);
  assertIntegerOperand(by, 'by', 'increment', target.attribute);

  const out = await ddb.send(
    new UpdateItemCommand({
      TableName: target.tableName,
      Key: target.key,
      UpdateExpression: `ADD ${attributeRef} ${operandRef}`,
      ExpressionAttributeNames: { [attributeRef]: target.attribute },
      ExpressionAttributeValues: { [operandRef]: { N: String(by) } },
      ReturnValues: 'UPDATED_NEW',
    }),
    sendOptions,
  );

  return atomicNumber(out.Attributes, target.attribute);
}

/**
 * Move `attribute` to `value` only when that moves it forward.
 *
 * The write is conditional on the attribute being absent or smaller, so a
 * concurrent writer that already moved the floor further makes this call a no-op
 * instead of a regression. A no-op returns `advanced: false` with the value the
 * attribute holds; it never throws. The reported value of a no-op comes from a
 * read after the condition failed — that read only reports, because DynamoDB
 * already made the decision atomically.
 */
export async function advanceAttribute(
  ddb: DynamoDBClient,
  sendOptions: SendOptions | undefined,
  model: Model,
  key: Record<string, unknown>,
  attribute: string,
  value: number,
): Promise<AdvanceResult> {
  const target = resolveAtomicTarget(model, key, attribute);
  assertIntegerOperand(value, 'value', 'advance', target.attribute);

  try {
    const out = await ddb.send(
      new UpdateItemCommand({
        TableName: target.tableName,
        Key: target.key,
        UpdateExpression: `SET ${attributeRef} = ${operandRef}`,
        ConditionExpression: `attribute_not_exists(${attributeRef}) OR ${attributeRef} < ${operandRef}`,
        ExpressionAttributeNames: { [attributeRef]: target.attribute },
        ExpressionAttributeValues: { [operandRef]: { N: String(value) } },
        ReturnValues: 'UPDATED_NEW',
      }),
      sendOptions,
    );

    return {
      advanced: true,
      value: atomicNumber(out.Attributes, target.attribute),
    };
  } catch (err) {
    // The condition failing is how a no-op is reported. Anything else stays an
    // error, so a real fault is never mistaken for a lost race.
    if (!hasTheorydbErrorCode(mapDynamoError(err), 'ErrConditionFailed'))
      throw err;
  }

  const held = await ddb.send(
    new GetItemCommand({
      TableName: target.tableName,
      Key: target.key,
      ConsistentRead: true,
      ProjectionExpression: attributeRef,
      ExpressionAttributeNames: { [attributeRef]: target.attribute },
    }),
    sendOptions,
  );

  return { advanced: false, value: atomicNumber(held.Item, target.attribute) };
}

function atomicNumber(
  attributes: Record<string, AttributeValue> | undefined,
  attribute: string,
): number {
  const av = attributes?.[attribute];
  if (av === undefined) return 0;
  if (!('N' in av) || av.N === undefined) {
    throw new TheorydbError(
      'ErrInvalidModel',
      `Attribute ${attribute} is not a number`,
    );
  }
  const parsed = Number(av.N);
  if (!Number.isFinite(parsed) || !Number.isInteger(parsed)) {
    throw new TheorydbError(
      'ErrInvalidModel',
      `Attribute ${attribute} is not an integer: ${av.N}`,
    );
  }
  return parsed;
}
