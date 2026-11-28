import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import test from 'node:test';

import { parse } from 'yaml';

import { TheorydbClient } from '../../src/client.js';
import { defineModel } from '../../src/model.js';
import { createStatefulDynamoDBClient } from '../../src/testkit/index.js';

// The shared atomic-primitives table the Go, TypeScript and Python suites all
// consume. It is resolved from this file's own URL so the path holds however the
// suite is launched.
const ATOMIC_PRIMITIVES_PATH = new URL(
  '../../../contract-tests/serialization/atomic-primitives.yml',
  import.meta.url,
);

type AtomicPrimitivesTable = {
  version: number;
  name: string;
  runtimes: string[];
  primitives: string[];
  facts: Record<string, Record<string, string>>;
};

function loadAtomicPrimitives(): AtomicPrimitivesTable {
  assert.ok(
    existsSync(ATOMIC_PRIMITIVES_PATH),
    `the shared atomic-primitives table must exist at ${ATOMIC_PRIMITIVES_PATH.pathname}`,
  );
  const table = parse(
    readFileSync(ATOMIC_PRIMITIVES_PATH, 'utf8'),
  ) as AtomicPrimitivesTable;
  assert.equal(table.version, 1);
  assert.ok(Object.keys(table.facts).length > 0);
  return table;
}

const AtomicPrimitives = defineModel({
  name: 'AtomicPrimitives',
  table: { name: 'atomic_primitives' },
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

const NonNumeric = defineModel({
  name: 'NonNumeric',
  table: { name: 'atomic_validation' },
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

function newClient(): TheorydbClient {
  const { client } = createStatefulDynamoDBClient();
  return new TheorydbClient(client).register(AtomicPrimitives, NonNumeric);
}

// observe runs every behaviour the shared table names and reports, per fact,
// whether this runtime satisfied it.
async function observe(): Promise<Record<string, boolean>> {
  const observed: Record<string, boolean> = {};
  const item = (partition: string) => ({ PK: partition, SK: 'STATE' });

  // --- increment ---------------------------------------------------------
  const increment = newClient();
  const fresh = item('INCREMENT#FRESH');
  const first = await increment.increment('AtomicPrimitives', fresh, 'counter');
  observed['increment_fresh_item_reports_operand'] = first === 1;
  observed['increment_reports_the_written_value'] = first === 1;

  const second = await increment.increment(
    'AtomicPrimitives',
    fresh,
    'counter',
  );
  observed['increment_accumulates'] = second === 2;

  // A negative operand decrements: the same ADD operator, not a second path.
  const back = await increment.increment(
    'AtomicPrimitives',
    fresh,
    'counter',
    -2,
  );
  observed['increment_accepts_a_negative_operand'] = back === 0;

  // An increment against an item that does not exist yet creates it with the
  // counter alone.
  const absent = newClient();
  const value = await absent.increment(
    'AtomicPrimitives',
    item('INCREMENT#ABSENT'),
    'counter',
    7,
  );
  observed['increment_fresh_item_reports_operand'] =
    observed['increment_fresh_item_reports_operand'] === true && value === 7;

  // --- advance -----------------------------------------------------------
  const advance = newClient();
  const floor = item('ADVANCE#FLOOR');

  const fromAbsent = await advance.advance(
    'AtomicPrimitives',
    floor,
    'floor',
    10,
  );
  observed['advance_from_absent_reports_advanced'] =
    fromAbsent.advanced && fromAbsent.value === 10;

  const forward = await advance.advance('AtomicPrimitives', floor, 'floor', 20);
  observed['advance_forward_reports_advanced'] =
    forward.advanced && forward.value === 20;

  const backwards = await advance.advance(
    'AtomicPrimitives',
    floor,
    'floor',
    5,
  );
  observed['advance_backwards_reports_not_advanced'] = !backwards.advanced;
  observed['advance_backwards_keeps_the_higher_value'] = backwards.value === 20;

  const equal = await advance.advance('AtomicPrimitives', floor, 'floor', 20);
  observed['advance_equal_reports_not_advanced'] =
    !equal.advanced && equal.value === 20;

  // The no-ops must not have written anything: a later forward advance still
  // starts from 20.
  const stillForward = await advance.advance(
    'AtomicPrimitives',
    floor,
    'floor',
    21,
  );
  observed['advance_backwards_keeps_the_higher_value'] =
    observed['advance_backwards_keeps_the_higher_value'] === true &&
    stillForward.advanced &&
    stillForward.value === 21;

  return observed;
}

void test('shared atomic-primitives table: TypeScript column', async () => {
  const table = loadAtomicPrimitives();
  assert.ok(table.runtimes.includes('ts'));
  assert.deepEqual([...table.primitives].sort(), ['advance', 'increment']);

  const observed = await observe();

  for (const [fact, column] of Object.entries(table.facts)) {
    const want = column.ts;
    assert.ok(want !== undefined, `fact ${fact} declares no ts expectation`);

    const got = observed[fact];
    assert.ok(got !== undefined, `the ts suite does not observe fact ${fact}`);
    assert.equal(got, want === 'true', `ts column of fact ${fact}`);
  }

  for (const fact of Object.keys(observed)) {
    assert.ok(
      table.facts[fact] !== undefined,
      `the ts suite observes ${fact}, which the shared table does not declare`,
    );
  }
});

void test('atomic primitives refuse attributes they must not rewrite', async () => {
  const theorydb = newClient();
  const key = { PK: 'VALIDATION', SK: 'STATE' };

  for (const attribute of ['PK', 'SK', 'noSuchAttribute']) {
    await assert.rejects(
      theorydb.increment('AtomicPrimitives', key, attribute),
      /ErrInvalidModel|Unknown attribute|primary key/,
      `increment must refuse attribute ${attribute}`,
    );
    await assert.rejects(
      theorydb.advance('AtomicPrimitives', key, attribute, 1),
      /ErrInvalidModel|Unknown attribute|primary key/,
      `advance must refuse attribute ${attribute}`,
    );
  }

  await assert.rejects(
    theorydb.increment('NonNumeric', key, 'label'),
    /must be a numeric attribute/,
    'increment must refuse a non-numeric attribute',
  );
});

// A fractional operand is a type-valid `number`, so the runtime has to refuse it
// itself. Go refuses by type (`int64`); Python refuses before the request. This
// pins the TypeScript side: nothing is sent, so nothing durable happens, and a
// retry cannot double-apply a write the caller was told had failed.
void test('a non-integer operand is refused before the write', async () => {
  const { client, fake } = createStatefulDynamoDBClient();
  const theorydb = new TheorydbClient(client).register(AtomicPrimitives);
  const key = { PK: 'OPERAND', SK: 'STATE' };

  await assert.rejects(
    theorydb.increment('AtomicPrimitives', key, 'counter', 0.5),
    /must be an integer/,
    'increment must refuse a fractional by',
  );
  await assert.rejects(
    theorydb.advance('AtomicPrimitives', key, 'floor', 10.5),
    /must be an integer/,
    'advance must refuse a fractional value',
  );
  await assert.rejects(
    theorydb.increment('AtomicPrimitives', key, 'counter', Number.NaN),
    /must be an integer/,
    'increment must refuse a non-finite by',
  );

  assert.equal(
    fake.items('atomic_primitives').length,
    0,
    'a refused operand must not reach the table',
  );

  // A legal operand still works on the same key.
  assert.equal(
    await theorydb.increment('AtomicPrimitives', key, 'counter', 2),
    2,
    'the primitive still serves an integer operand',
  );
});
