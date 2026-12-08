import assert from 'node:assert/strict';
import { existsSync, readFileSync } from 'node:fs';
import { test } from 'node:test';

import { parse } from 'yaml';

import {
  decideIsrCreation,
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

type AccountingFixture = {
  schema: string;
  scope: FixtureScope;
  key_vectors: KeyVector[];
  refusal_codes: string[];
  decision_cases: DecisionCase[];
  reap_cases: ReapCase[];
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
