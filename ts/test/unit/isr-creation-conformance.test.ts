import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { test } from 'node:test';

import {
  CreateTableCommand,
  type DynamoDBClient,
} from '@aws-sdk/client-dynamodb';
import { parse } from 'yaml';

import {
  createIsrCreationStore,
  decideIsrCreation,
  isLostAttempt,
  ISR_CREATION_REFUSAL_CODES,
  ISR_CREATION_SCHEMA_VERSION,
  isrCreationBudgetKey,
  isrCreationEntryKey,
  isrCreationErrorCode,
  isrCreationScopeCanonical,
  isrCreationScopeDigest,
  isrCreationVariantDigest,
  isReapableIsrEntry,
  type IsrCreationBudgetRow,
  type IsrCreationEntryRow,
  type IsrCreationScope,
} from '../../src/isr-creation.js';
import { TheorydbError } from '../../src/errors.js';
import { createStatefulDynamoDBClient } from '../../src/testkit/index.js';

// The shared, language-neutral statement of the accounting contract that the Go,
// TypeScript and Python suites all consume. It is resolved from this file's own
// URL so the path holds however the suite is launched.
const FIXTURE_PATH = new URL(
  '../../../contract-tests/isr-creation/accounting.yml',
  import.meta.url,
);

type FixtureScope = { tenant: string; route: string; policy: string };

type KeyVector = {
  name: string;
  op: 'scope_canonical' | 'scope_digest' | 'budget_key' | 'entry_key';
  scope?: FixtureScope;
  cache_key?: string;
  expect?: string;
  expect_partition?: string;
  expect_sort?: string;
  expect_partition_not?: string;
};

type FixtureRow = {
  present?: boolean;
  schema_version?: string;
  capacity_limit?: number;
  active_entries?: number;
  creation_state?: string;
  owner_id?: string;
  lease_token?: string;
  lease_expires_at?: number;
  fresh_until?: number;
  generated_at?: number;
  revalidate_seconds?: number;
  html_pointer?: string;
};

type DecisionCase = {
  name: string;
  now: number;
  capacity_limit: number;
  owner_id?: string;
  lease_duration_seconds?: number;
  budget: FixtureRow;
  entry: FixtureRow;
  expect: {
    kind: string;
    code?: string;
    token_source?: string;
    existing_token?: string;
    create_budget?: boolean;
    serves_fresh?: boolean;
    fresh_html_pointer?: string;
    fresh_exposes_lease?: boolean;
  };
};

type ReapCase = {
  name: string;
  now: number;
  row: FixtureRow;
  expect_reapable: boolean;
};

type ConflictClassification = {
  retry_classes: string[];
  propagate_classes: string[];
  exhaustion: { attempts: number; expect_code: string };
};

type ReadConsistencyCase = {
  name: string;
  op: 'get_item' | 'query';
  consistent_read: boolean;
};

type AccountingFixture = {
  schema: string;
  scope: FixtureScope;
  key_vectors: KeyVector[];
  refusal_codes: string[];
  decision_cases: DecisionCase[];
  reap_cases: ReapCase[];
  read_consistency: ReadConsistencyCase[];
  conflict_classification: ConflictClassification;
};

function loadFixture(): AccountingFixture {
  assert.ok(
    existsSync(FIXTURE_PATH),
    `the shared ISR creation accounting fixture must exist at ${FIXTURE_PATH.pathname}`,
  );
  const fixture = parse(
    readFileSync(FIXTURE_PATH, 'utf8'),
  ) as AccountingFixture;
  assert.equal(fixture.schema, 'isr_creation_accounting.v1');
  return fixture;
}

function scopeOf(value: FixtureScope): IsrCreationScope {
  return { tenant: value.tenant, route: value.route, policy: value.policy };
}

function budgetOf(row: FixtureRow): IsrCreationBudgetRow | null {
  if (row.present === false) return null;
  return {
    pk: 'pk',
    sk: 'sk',
    schemaVersion: row.schema_version ?? ISR_CREATION_SCHEMA_VERSION,
    capacityLimit: row.capacity_limit ?? 0,
    activeEntries: row.active_entries ?? 0,
  };
}

function entryOf(row: FixtureRow): IsrCreationEntryRow | null {
  if (row.present === false) return null;
  if (!row.creation_state) return null;
  const entry: IsrCreationEntryRow = {
    pk: 'pk',
    sk: 'sk',
    schemaVersion: row.schema_version ?? ISR_CREATION_SCHEMA_VERSION,
    creationState: row.creation_state,
  };
  if (row.owner_id !== undefined) entry.ownerId = row.owner_id;
  if (row.lease_token !== undefined) entry.leaseToken = row.lease_token;
  if (row.lease_expires_at !== undefined)
    entry.leaseExpiresAt = row.lease_expires_at;
  if (row.fresh_until !== undefined) entry.freshUntil = row.fresh_until;
  if (row.generated_at !== undefined) entry.generatedAt = row.generated_at;
  if (row.revalidate_seconds !== undefined)
    entry.revalidateSeconds = row.revalidate_seconds;
  if (row.html_pointer !== undefined) entry.htmlPointer = row.html_pointer;
  return entry;
}

const ISR_READ_OPS = ['get_item', 'query'] as const;

/**
 * Problems with the fixture's read-discipline rows, checked per row and never
 * per op.
 *
 * Folding the declarations of one op together lets a single true row mask a
 * sibling row that pins an eventually consistent read: the op still looks
 * covered, so the very regression the section exists to forbid would pass. Each
 * row states one request a runtime compiles, and each has to hold on its own.
 */
function readConsistencyViolations(
  rows: readonly ReadConsistencyCase[],
): string[] {
  const declared = new Set<string>();
  const problems: string[] = [];
  for (const row of rows) {
    const name = row.name || '<unnamed>';
    if (!(ISR_READ_OPS as readonly string[]).includes(row.op)) {
      problems.push(
        `${name}: op ${JSON.stringify(row.op)} is not one of ${ISR_READ_OPS.join(' ')}`,
      );
      continue;
    }
    if (row.consistent_read !== true) {
      problems.push(`${name}: consistent_read must be true`);
    }
    declared.add(row.op);
  }
  for (const op of ISR_READ_OPS) {
    if (!declared.has(op)) {
      problems.push(`the fixture must declare a ${op} read`);
    }
  }
  return problems;
}

void test('shared ISR creation accounting fixture: TypeScript column', async (t) => {
  const fixture = loadFixture();
  const scope = scopeOf(fixture.scope);

  await t.test('key vectors', async (vectors) => {
    assert.ok(fixture.key_vectors.length > 0);
    for (const vector of fixture.key_vectors) {
      await vectors.test(vector.name, () => {
        const active = vector.scope ? scopeOf(vector.scope) : scope;
        switch (vector.op) {
          case 'scope_canonical':
            assert.equal(isrCreationScopeCanonical(active), vector.expect);
            break;
          case 'scope_digest':
            assert.equal(isrCreationScopeDigest(active), vector.expect);
            break;
          case 'budget_key': {
            const key = isrCreationBudgetKey(active);
            if (vector.expect_partition_not) {
              assert.notEqual(key.pk, vector.expect_partition_not);
            }
            if (vector.expect_partition) {
              assert.equal(key.pk, vector.expect_partition);
            }
            if (vector.expect_sort) assert.equal(key.sk, vector.expect_sort);
            break;
          }
          case 'entry_key': {
            const key = isrCreationEntryKey(active, vector.cache_key ?? '');
            assert.equal(key.pk, vector.expect_partition);
            assert.equal(key.sk, vector.expect_sort);
            break;
          }
          default: {
            assert.fail(`unknown fixture op ${String(vector.op)}`);
          }
        }
      });
    }
  });

  await t.test('refusal codes', () => {
    assert.deepEqual([...ISR_CREATION_REFUSAL_CODES], fixture.refusal_codes);
  });

  await t.test('decision cases', async (cases) => {
    assert.ok(fixture.decision_cases.length > 0);
    for (const testCase of fixture.decision_cases) {
      await cases.test(testCase.name, () => {
        const request = {
          ownerId: testCase.owner_id ?? 'worker-a',
          nowUnix: testCase.now,
          leaseDurationSeconds: testCase.lease_duration_seconds ?? 30,
          capacityLimit: testCase.capacity_limit,
        };
        const snapshot = {
          budget: budgetOf(testCase.budget),
          entry: entryOf(testCase.entry),
        };

        if (testCase.expect.kind === 'error') {
          assert.throws(
            () => decideIsrCreation(request, snapshot),
            (err: unknown) =>
              isrCreationErrorCode(err) === testCase.expect.code,
          );
          return;
        }

        const decision = decideIsrCreation(request, snapshot);
        assert.equal(decision.kind, testCase.expect.kind);
        assert.equal(decision.code, testCase.expect.code ?? '');
        if (testCase.expect.token_source) {
          assert.equal(decision.tokenSource, testCase.expect.token_source);
        }
        if (testCase.expect.existing_token) {
          assert.equal(decision.existingToken, testCase.expect.existing_token);
        }
        assert.equal(
          decision.createBudget,
          testCase.expect.create_budget ?? false,
        );
        if (testCase.expect.serves_fresh) {
          assert.ok(
            decision.fresh,
            'a fresh refusal carries the entry it serves',
          );
          assert.equal(
            decision.fresh.htmlPointer,
            testCase.expect.fresh_html_pointer,
          );
        }
        if (testCase.expect.fresh_exposes_lease !== undefined) {
          assert.ok(decision.fresh);
          assert.equal(
            decision.fresh.leaseToken !== '',
            testCase.expect.fresh_exposes_lease,
          );
        }
      });
    }
  });

  await t.test('conflict classification', () => {
    const classification = fixture.conflict_classification;
    const errors = new Map<string, unknown>([
      [
        'condition_failed',
        new TheorydbError('ErrConditionFailed', 'condition failed'),
      ],
      [
        'transaction_conflict',
        new TheorydbError('ErrTransactionConflict', 'conflict'),
      ],
      ['throttled', new TheorydbError('ErrThrottled', 'throttled')],
      [
        'transaction_failed',
        new TheorydbError('ErrTransactionFailed', 'failed'),
      ],
      ['item_not_found', new TheorydbError('ErrItemNotFound', 'not found')],
      ['unknown_error', new Error('transport closed')],
    ]);
    assert.ok(classification.retry_classes.length > 0);
    assert.ok(classification.propagate_classes.length > 0);
    for (const name of classification.retry_classes) {
      const err = errors.get(name);
      assert.ok(err, `the runtime must implement the ${name} class`);
      assert.equal(isLostAttempt(err), true, `${name} must be retried`);
    }
    for (const name of classification.propagate_classes) {
      const err = errors.get(name);
      assert.ok(err, `the runtime must implement the ${name} class`);
      assert.equal(isLostAttempt(err), false, `${name} must propagate`);
    }
    assert.ok(classification.exhaustion.attempts > 0);
    assert.ok(
      ISR_CREATION_REFUSAL_CODES.includes(
        classification.exhaustion.expect_code as never,
      ),
      'an exhausted conflict must report a declared refusal code',
    );
    assert.equal(isLostAttempt(new Error('transport closed')), false);
  });

  await t.test('read consistency', async () => {
    // The fixture declares the read discipline; the store must issue it. The
    // stateful seam records the read mode of every GetItem and Query the store
    // compiles, so an eventually consistent read cannot pass unobserved.
    assert.ok(fixture.read_consistency.length > 0);
    assert.deepEqual(
      readConsistencyViolations(fixture.read_consistency),
      [],
      'every read_consistency row must pin a strongly consistent read',
    );

    const { client, fake } = createStatefulDynamoDBClient();
    const ddb = client as unknown as DynamoDBClient;
    await client.send(
      new CreateTableCommand({
        TableName: 'isr_creation_accounting_conformance',
        KeySchema: [
          { AttributeName: 'pk', KeyType: 'HASH' },
          { AttributeName: 'sk', KeyType: 'RANGE' },
        ],
        AttributeDefinitions: [
          { AttributeName: 'pk', AttributeType: 'S' },
          { AttributeName: 'sk', AttributeType: 'S' },
        ],
        BillingMode: 'PAY_PER_REQUEST',
      }),
    );
    const store = createIsrCreationStore({
      ddb,
      tableName: 'isr_creation_accounting_conformance',
      scope,
      capacityLimit: 2,
      ttlGraceSeconds: 3_600,
      now: () => 1_000,
      token: () => 'token-fixed',
    });
    await store.budget();
    await store.get('/products/red?color=red');
    await store.acquire({
      cacheKey: '/products/red?color=red',
      ownerId: 'worker-a',
    });
    await store.reapExpired(11_000, 5);

    const reads = fake.reads();
    const getReads = reads.filter((read) => read.op === 'get_item');
    const queryReads = reads.filter((read) => read.op === 'query');
    assert.ok(
      getReads.length >= 2,
      'the store must read the entry and the budget',
    );
    assert.ok(queryReads.length >= 1, 'reaping must read the expired rows');
    for (const read of reads) {
      assert.equal(
        read.consistentRead,
        true,
        `every ${read.op} the store issues must be strongly consistent`,
      );
    }
  });

  await t.test('reap cases', async (cases) => {
    assert.ok(fixture.reap_cases.length > 0);
    for (const testCase of fixture.reap_cases) {
      await cases.test(testCase.name, () => {
        assert.equal(
          isReapableIsrEntry(entryOf(testCase.row), testCase.now),
          testCase.expect_reapable,
        );
      });
    }
  });
});

void test('variant digests distinguish query variants', () => {
  assert.notEqual(
    isrCreationVariantDigest('/products/red-shoes?color=red'),
    isrCreationVariantDigest('/products/red-shoes?color=blue'),
  );
});

// The fixture section is only a control if a false row fails it. This is the
// failing-first peer of the Go and Python checks: it takes the shipped
// read_consistency rows, adds one eventually consistent row beside the true rows
// for the same op, and requires the checker to name it. Under a per-op OR that
// row is invisible, because the sibling true row already covers the op.
void test('read consistency rejects a false row masked by a true row', () => {
  const fixture = loadFixture();

  assert.deepEqual(
    readConsistencyViolations(fixture.read_consistency),
    [],
    'the shipped fixture rows must all pin a strongly consistent read',
  );

  const masked: ReadConsistencyCase[] = [
    ...fixture.read_consistency,
    {
      name: 'a masked eventually consistent entry read',
      op: 'get_item',
      consistent_read: false,
    },
  ];
  const violations = readConsistencyViolations(masked);
  assert.ok(
    violations.length > 0,
    'a false row must fail even when a true row covers the same op',
  );
  assert.ok(
    violations.includes(
      'a masked eventually consistent entry read: consistent_read must be true',
    ),
    `the false row must be named, got ${JSON.stringify(violations)}`,
  );

  // A flipped shipped row is the same defect without an invented name.
  const first = fixture.read_consistency[0];
  assert.ok(first, 'the fixture must declare at least one read row');
  const flipped = fixture.read_consistency.map((row, index) =>
    index === 0 ? { ...row, consistent_read: false } : row,
  );
  const flippedViolations = readConsistencyViolations(flipped);
  assert.ok(flippedViolations.length > 0);
  assert.ok(
    flippedViolations.includes(`${first.name}: consistent_read must be true`),
    `the flipped row must be named, got ${JSON.stringify(flippedViolations)}`,
  );

  // Coverage is still required: dropping an op is a missing statement, not a
  // vacuously satisfied one.
  const onlyGets = fixture.read_consistency.filter((row) => row.op !== 'query');
  assert.ok(readConsistencyViolations(onlyGets).length > 0);

  const unknown = readConsistencyViolations([
    { name: 'an unknown op', op: 'scan' as never, consistent_read: true },
  ]);
  assert.ok(
    unknown.includes('an unknown op: op "scan" is not one of get_item query'),
    `an unknown op must be named, got ${JSON.stringify(unknown)}`,
  );
});
