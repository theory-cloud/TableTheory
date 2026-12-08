import { createHash, randomBytes } from 'node:crypto';

import type { AttributeValue, DynamoDBClient } from '@aws-sdk/client-dynamodb';

import { TheorydbClient } from './client.js';
import { hasTheorydbErrorCode } from './errors.js';
import { defineModel, type Model } from './model.js';

/**
 * Fleet-wide ISR creation accounting for FaceTheory-style incremental static
 * regeneration.
 *
 * A per-runtime variant bound keeps one process under a limit; it cannot keep a
 * fleet under one, because every instance may admit the same number of fresh
 * entries. This module is the shared model a fleet agrees on: one budget row per
 * accounting scope and one counted entry row per ISR cache key, admitted only by
 * a strongly consistent conditional transaction that reads the budget.
 *
 * There is deliberately no local counter: admission, refusal, commit, release and
 * expiry all resolve against DynamoDB's conditional write, so two independent
 * instances observably cannot jointly exceed the configured capacity.
 *
 * The canonical semantics are specified in
 * docs/facetheory/isr-creation-accounting.md and pinned for Go, TypeScript and
 * Python by contract-tests/isr-creation/accounting.yml.
 */

/** The accounting schema this module writes. */
export const ISR_CREATION_SCHEMA_VERSION = '1';

/** An entry whose creation is in flight and owned by one lease holder. */
export const ISR_CREATION_STATE_LEASED = 'LEASED';

/** An entry whose generation committed and which is still fresh. */
export const ISR_CREATION_STATE_FRESH = 'FRESH';

/**
 * Refusal codes. These strings are the cross-runtime contract: Go returns them as
 * an error code, TypeScript as an IsrCreationError code and Python as the
 * exception class's code attribute.
 */
export const ISR_CREATION_REFUSAL_CODES = [
  'isr_creation_capacity_exceeded',
  'isr_creation_already_fresh',
  'isr_creation_lease_held',
  'isr_creation_lease_expired',
  'isr_creation_not_owner',
  'isr_creation_capacity_config_mismatch',
  'isr_creation_schema_unsupported',
  'isr_creation_contended',
  'isr_creation_invalid_request',
] as const;

export type IsrCreationRefusalCode =
  (typeof ISR_CREATION_REFUSAL_CODES)[number];

/** One accounting scope: the unit a fleet-wide capacity limit bounds. */
export interface IsrCreationScope {
  readonly tenant: string;
  readonly route: string;
  readonly policy: string;
}

/** `admit_new` and `admit_takeover` consume or reuse a counted slot; `renew` does neither. */
export type IsrCreationDecisionKind =
  'admit_new' | 'admit_takeover' | 'renew' | 'refuse';

export interface IsrCreationBudgetRow {
  pk: string;
  sk: string;
  schemaVersion?: string;
  capacityLimit: number;
  activeEntries: number;
}

export interface IsrCreationEntryRow {
  pk: string;
  sk: string;
  schemaVersion?: string;
  creationState: string;
  ownerId?: string;
  leaseToken?: string;
  leaseExpiresAt?: number;
  freshUntil?: number;
  generatedAt?: number;
  revalidateSeconds?: number;
  htmlPointer?: string;
  contentType?: string;
  statusCode?: number;
  etag?: string;
}

/**
 * The runtime-neutral projection of one entry row: the value a FaceTheory
 * IsrMetaStore consumer maps onto its own IsrMetaRecord. A committed entry
 * exposes no lease, matching the consumer contract.
 */
export interface IsrCreationEntryView {
  schemaVersion: string;
  creationState: string;
  ownerId: string;
  leaseToken: string;
  leaseExpiresAt: number;
  generatedAt: number;
  revalidateSeconds: number;
  freshUntil: number;
  htmlPointer: string;
  contentType: string;
  statusCode: number;
  etag: string;
}

/** The strongly consistent view an admission decision reads. */
export interface IsrCreationSnapshot {
  budget: IsrCreationBudgetRow | null;
  entry: IsrCreationEntryRow | null;
}

export interface IsrCreationDecision {
  kind: IsrCreationDecisionKind;
  /** Set when kind is `refuse`; empty otherwise. */
  code: IsrCreationRefusalCode | '';
  tokenSource: 'new' | 'existing';
  existingToken: string;
  /** The fresh entry a `isr_creation_already_fresh` refusal serves. */
  fresh: IsrCreationEntryView | null;
  createBudget: boolean;
}

export interface IsrCreationAcquireRequest {
  ownerId: string;
  nowUnix: number;
  leaseDurationSeconds: number;
  capacityLimit: number;
}

/** The typed refusal every operation reports. */
export class IsrCreationError extends Error {
  constructor(
    readonly code: IsrCreationRefusalCode,
    message: string,
    /** The fresh entry an `already fresh` refusal carries. */
    readonly fresh: IsrCreationEntryView | null = null,
  ) {
    super(`${code}: ${message}`);
    this.name = 'IsrCreationError';
  }
}

/** Returns the refusal code carried by an error, or '' for anything else. */
export function isrCreationErrorCode(err: unknown): string {
  return err instanceof IsrCreationError ? err.code : '';
}

function refuse(
  code: IsrCreationRefusalCode,
  message: string,
  fresh: IsrCreationEntryView | null = null,
): IsrCreationError {
  return new IsrCreationError(code, message, fresh);
}

function invalid(message: string): IsrCreationError {
  return refuse('isr_creation_invalid_request', message);
}

function validateKeyPart(name: string, value: string): void {
  if (value.length === 0) {
    throw invalid(`${name} is required`);
  }
  for (const character of value) {
    if (character === '\n' || character === '\r') {
      throw invalid(`${name} must not contain a line break`);
    }
    if (character.charCodeAt(0) < 0x20 || character.charCodeAt(0) === 0x7f) {
      throw invalid(`${name} must not contain a control character`);
    }
  }
}

function digestHex(value: string): string {
  return createHash('sha256').update(value, 'utf8').digest('hex');
}

/**
 * The language-neutral canonical scope string. One scope is the tenant, the route
 * pattern and the ISR policy version: the triple a fleet-wide capacity bounds.
 */
export function isrCreationScopeCanonical(scope: IsrCreationScope): string {
  validateKeyPart('tenant', scope.tenant);
  validateKeyPart('route', scope.route);
  validateKeyPart('policy', scope.policy);
  return (
    'isr-creation-scope:v1\n' +
    `tenant=${scope.tenant}\n` +
    `route=${scope.route}\n` +
    `policy=${scope.policy}\n`
  );
}

/** The lowercase hex SHA-256 of the canonical scope string. */
export function isrCreationScopeDigest(scope: IsrCreationScope): string {
  return digestHex(isrCreationScopeCanonical(scope));
}

/** The partition and sort key of a scope's budget row. */
export function isrCreationBudgetKey(scope: IsrCreationScope): {
  pk: string;
  sk: string;
} {
  return { pk: `ISRCREATE#${isrCreationScopeDigest(scope)}`, sk: 'BUDGET' };
}

/** The lowercase hex SHA-256 of the canonical variant string of one cache key. */
export function isrCreationVariantDigest(cacheKey: string): string {
  validateKeyPart('cacheKey', cacheKey);
  return digestHex(`isr-creation-variant:v1\ncache_key=${cacheKey}\n`);
}

/** The partition and sort key of one counted entry row. */
export function isrCreationEntryKey(
  scope: IsrCreationScope,
  cacheKey: string,
): { pk: string; sk: string } {
  const { pk } = isrCreationBudgetKey(scope);
  return { pk, sk: `ENTRY#${isrCreationVariantDigest(cacheKey)}` };
}

/** A row written before the schema attribute existed carries no version and is v1. */
export function isrCreationSchemaSupported(
  version: string | undefined,
): boolean {
  return (
    version === undefined ||
    version === '' ||
    version === ISR_CREATION_SCHEMA_VERSION
  );
}

/** Projects an entry row onto the runtime-neutral view. */
export function isrCreationEntryView(
  row: IsrCreationEntryRow | null,
): IsrCreationEntryView {
  const committed = row?.creationState === ISR_CREATION_STATE_FRESH;
  return {
    schemaVersion: row?.schemaVersion ?? '',
    creationState: row?.creationState ?? '',
    ownerId: committed ? '' : (row?.ownerId ?? ''),
    leaseToken: committed ? '' : (row?.leaseToken ?? ''),
    leaseExpiresAt: committed ? 0 : (row?.leaseExpiresAt ?? 0),
    generatedAt: row?.generatedAt ?? 0,
    revalidateSeconds: row?.revalidateSeconds ?? 0,
    freshUntil: row?.freshUntil ?? 0,
    htmlPointer: row?.htmlPointer ?? '',
    contentType: row?.contentType ?? '',
    statusCode: row?.statusCode ?? 0,
    etag: row?.etag ?? '',
  };
}

/** Freshness is decided by generatedAt+revalidateSeconds, never by DynamoDB TTL. */
export function isIsrEntryFresh(
  view: IsrCreationEntryView,
  nowUnix: number,
): boolean {
  return (
    view.creationState === ISR_CREATION_STATE_FRESH && view.freshUntil > nowUnix
  );
}

/**
 * Reports whether an entry row may be reclaimed at nowUnix.
 *
 * A row is reclaimable only when it is past its own boundary: a fresh entry that
 * is no longer fresh, or a lease whose window closed. A row that was re-leased or
 * re-committed after the caller read it is not reclaimable, which is what keeps
 * reaping from deleting fresh content.
 */
export function isReapableIsrEntry(
  row: IsrCreationEntryRow | null,
  nowUnix: number,
): boolean {
  if (!row) return false;
  if (row.creationState === ISR_CREATION_STATE_FRESH) {
    return (row.freshUntil ?? 0) > 0 && (row.freshUntil ?? 0) <= nowUnix;
  }
  if (row.creationState === ISR_CREATION_STATE_LEASED) {
    return (row.leaseExpiresAt ?? 0) <= nowUnix;
  }
  return false;
}

function validateAcquireRequest(request: IsrCreationAcquireRequest): void {
  if (request.ownerId === '') throw invalid('ownerId is required');
  if (request.nowUnix <= 0) throw invalid('nowUnix must be > 0');
  if (request.leaseDurationSeconds <= 0) {
    throw invalid('leaseDurationSeconds must be > 0');
  }
  if (request.capacityLimit <= 0) throw invalid('capacityLimit must be > 0');
}

/**
 * Classifies one acquire attempt against a strongly consistent snapshot.
 *
 * The order of the rules is the contract:
 *
 * 1. a stored row or budget the runtime cannot interpret fails closed;
 * 2. a configured capacity that disagrees with the stored budget fails closed, so
 *    two instances can never enforce different caps on one scope;
 * 3. a fresh entry is served as a refusal that carries it - no lease, no commit,
 *    no write, and no stale entry is ever served merely because it exists;
 * 4. a live lease the same owner holds is renewed, and a live lease another owner
 *    holds is refused - a retry never double counts and never steals;
 * 5. an expired entry is taken over without consuming a second slot;
 * 6. only a key with no counted entry consumes capacity, and only while the
 *    budget is below its limit.
 */
export function decideIsrCreation(
  request: IsrCreationAcquireRequest,
  snapshot: IsrCreationSnapshot,
): IsrCreationDecision {
  validateAcquireRequest(request);

  if (snapshot.budget) {
    if (!isrCreationSchemaSupported(snapshot.budget.schemaVersion)) {
      throw refuse(
        'isr_creation_schema_unsupported',
        `budget carries unsupported schema version ${String(snapshot.budget.schemaVersion)}`,
      );
    }
    if (snapshot.budget.capacityLimit !== request.capacityLimit) {
      throw refuse(
        'isr_creation_capacity_config_mismatch',
        `stored capacity ${snapshot.budget.capacityLimit} differs from configured capacity ${request.capacityLimit}`,
      );
    }
  }

  const entry = snapshot.entry;
  if (entry) {
    if (!isrCreationSchemaSupported(entry.schemaVersion)) {
      throw refuse(
        'isr_creation_schema_unsupported',
        `entry carries unsupported schema version ${String(entry.schemaVersion)}`,
      );
    }
    if (
      entry.creationState === ISR_CREATION_STATE_FRESH &&
      (entry.freshUntil ?? 0) > request.nowUnix
    ) {
      return {
        kind: 'refuse',
        code: 'isr_creation_already_fresh',
        tokenSource: 'new',
        existingToken: '',
        fresh: isrCreationEntryView(entry),
        createBudget: false,
      };
    }
    if (
      entry.creationState === ISR_CREATION_STATE_LEASED &&
      (entry.leaseExpiresAt ?? 0) > request.nowUnix
    ) {
      if (entry.ownerId === request.ownerId) {
        return {
          kind: 'renew',
          code: '',
          tokenSource: 'existing',
          existingToken: entry.leaseToken ?? '',
          fresh: null,
          createBudget: false,
        };
      }
      return {
        kind: 'refuse',
        code: 'isr_creation_lease_held',
        tokenSource: 'new',
        existingToken: '',
        fresh: null,
        createBudget: false,
      };
    }
    return {
      kind: 'admit_takeover',
      code: '',
      tokenSource: 'new',
      existingToken: '',
      fresh: null,
      createBudget: false,
    };
  }

  if (
    snapshot.budget &&
    snapshot.budget.activeEntries >= request.capacityLimit
  ) {
    return {
      kind: 'refuse',
      code: 'isr_creation_capacity_exceeded',
      tokenSource: 'new',
      existingToken: '',
      fresh: null,
      createBudget: false,
    };
  }

  return {
    kind: 'admit_new',
    code: '',
    tokenSource: 'new',
    existingToken: '',
    fresh: null,
    createBudget: snapshot.budget === null,
  };
}

const BUDGET_MODEL = 'IsrCreationBudget';
const ENTRY_MODEL = 'IsrCreationEntry';

/**
 * The canonical, table-agnostic model definitions, bound to a table name. The two
 * rows share one partition so every admission is a single-partition transaction,
 * and both carry the schema version a reader uses to fail closed on an unknown
 * shape.
 */
export function defineIsrCreationModels(tableName: string): {
  budget: Model;
  entry: Model;
} {
  const budget = defineModel({
    name: BUDGET_MODEL,
    table: { name: tableName },
    keys: {
      partition: { attribute: 'pk', type: 'S' },
      sort: { attribute: 'sk', type: 'S' },
    },
    attributes: [
      { attribute: 'pk', type: 'S', roles: ['pk'] },
      { attribute: 'sk', type: 'S', roles: ['sk'] },
      { attribute: 'schemaVersion', type: 'S', optional: true },
      { attribute: 'capacityLimit', type: 'N', required: true },
      { attribute: 'activeEntries', type: 'N', required: true },
      { attribute: 'createdAt', type: 'S', roles: ['created_at'] },
      { attribute: 'updatedAt', type: 'S', roles: ['updated_at'] },
    ],
  });

  const entry = defineModel({
    name: ENTRY_MODEL,
    table: { name: tableName },
    keys: {
      partition: { attribute: 'pk', type: 'S' },
      sort: { attribute: 'sk', type: 'S' },
    },
    attributes: [
      { attribute: 'pk', type: 'S', roles: ['pk'] },
      { attribute: 'sk', type: 'S', roles: ['sk'] },
      { attribute: 'schemaVersion', type: 'S', optional: true },
      { attribute: 'creationState', type: 'S', required: true },
      { attribute: 'ownerId', type: 'S', optional: true },
      { attribute: 'leaseToken', type: 'S', optional: true },
      { attribute: 'leaseExpiresAt', type: 'N', optional: true },
      { attribute: 'freshUntil', type: 'N', optional: true },
      { attribute: 'generatedAt', type: 'N', optional: true },
      { attribute: 'revalidateSeconds', type: 'N', optional: true },
      { attribute: 'htmlPointer', type: 'S', optional: true },
      { attribute: 'contentType', type: 'S', optional: true },
      { attribute: 'statusCode', type: 'N', optional: true },
      { attribute: 'etag', type: 'S', optional: true },
      { attribute: 'ttl', type: 'N', roles: ['ttl'], optional: true },
      { attribute: 'createdAt', type: 'S', roles: ['created_at'] },
      { attribute: 'updatedAt', type: 'S', roles: ['updated_at'] },
    ],
  });

  return { budget, entry };
}

/** Defaults for the store. They are code-level configuration, never environment knobs. */
export const ISR_CREATION_DEFAULT_LEASE_DURATION_SECONDS = 30;
export const ISR_CREATION_DEFAULT_TTL_GRACE_SECONDS = 24 * 60 * 60;
export const ISR_CREATION_DEFAULT_MAX_ATTEMPTS = 3;
export const ISR_CREATION_DEFAULT_REAP_LIMIT = 25;
export const ISR_CREATION_MAX_REAP_LIMIT = 100;

export interface IsrCreationStoreConfig {
  ddb: DynamoDBClient;
  tableName: string;
  scope: IsrCreationScope;
  /** The fleet-wide capacity of the scope. Required, > 0. */
  capacityLimit: number;
  /** An optional client to fork; the store always binds its own model registry. */
  client?: TheorydbClient;
  leaseDurationSeconds?: number;
  ttlGraceSeconds?: number;
  maxAttempts?: number;
  /** Reads the epoch-second clock. Tests inject it. */
  now?: () => number;
  /** Mints lease tokens. Tests inject it. */
  token?: () => string;
}

export interface IsrCreationAcquireInput {
  cacheKey: string;
  ownerId: string;
  nowMs?: number;
  nowUnix?: number;
  leaseDurationSeconds?: number;
}

export interface IsrCreationAcquireResult {
  admitted: boolean;
  kind: IsrCreationDecisionKind | '';
  leaseToken: string;
  leaseExpiresAt: number;
  activeEntries: number;
  /** The fresh entry a shared hit serves. */
  fresh: IsrCreationEntryView | null;
}

export interface IsrCreationCommitInput {
  cacheKey: string;
  ownerId: string;
  leaseToken: string;
  htmlPointer: string;
  generatedAtUnix: number;
  revalidateSeconds: number;
  contentType?: string;
  statusCode?: number;
  etag?: string;
  nowUnix?: number;
}

export interface IsrCreationReleaseInput {
  cacheKey: string;
  ownerId: string;
  leaseToken: string;
}

export interface IsrCreationReapResult {
  reaped: number;
  skipped: number;
}

function toNumber(value: unknown): number {
  if (value === undefined || value === null || value === '') return 0;
  const parsed = Number(value);
  return Number.isFinite(parsed) ? parsed : 0;
}

function toText(value: unknown): string {
  return typeof value === 'string' ? value : '';
}

function entryRowFromItem(item: Record<string, unknown>): IsrCreationEntryRow {
  return {
    pk: toText(item.pk),
    sk: toText(item.sk),
    schemaVersion: toText(item.schemaVersion),
    creationState: toText(item.creationState),
    ownerId: toText(item.ownerId),
    leaseToken: toText(item.leaseToken),
    leaseExpiresAt: toNumber(item.leaseExpiresAt),
    freshUntil: toNumber(item.freshUntil),
    generatedAt: toNumber(item.generatedAt),
    revalidateSeconds: toNumber(item.revalidateSeconds),
    htmlPointer: toText(item.htmlPointer),
    contentType: toText(item.contentType),
    statusCode: toNumber(item.statusCode),
    etag: toText(item.etag),
  };
}

function budgetRowFromItem(
  item: Record<string, unknown>,
): IsrCreationBudgetRow {
  return {
    pk: toText(item.pk),
    sk: toText(item.sk),
    schemaVersion: toText(item.schemaVersion),
    capacityLimit: toNumber(item.capacityLimit),
    activeEntries: toNumber(item.activeEntries),
  };
}

/**
 * Reports whether an accounting attempt was lost: the conditional check did not
 * hold, or DynamoDB canceled the transaction for a transaction conflict.
 *
 * Both mean the same thing to accounting - another writer moved the entry or the
 * budget between the read and the write - so both re-read and re-classify, and
 * exhausting the attempt budget reports `isr_creation_contended`.
 *
 * Every other failure propagates as itself. A throttled or generic transaction
 * failure is not contention, and reporting it as contention would hide a service
 * problem behind a capacity story the consumer treats as an ordinary refusal.
 * contract-tests/isr-creation/accounting.yml pins this classification and the Go,
 * TypeScript and Python suites each assert their own column.
 */
export function isLostAttempt(err: unknown): boolean {
  return (
    hasTheorydbErrorCode(err, 'ErrConditionFailed') ||
    hasTheorydbErrorCode(err, 'ErrTransactionConflict')
  );
}

/**
 * The fleet-wide ISR creation accounting store of one scope.
 *
 * The store keeps no local counter: every admission is one conditional
 * transaction over the scope's budget row, so the bound holds across independent
 * instances.
 */
export class IsrCreationStore {
  private readonly client: TheorydbClient;
  private readonly scope: IsrCreationScope;
  private readonly capacityLimit: number;
  private readonly leaseDurationSeconds: number;
  private readonly ttlGraceSeconds: number;
  private readonly maxAttempts: number;
  private readonly now: () => number;
  private readonly token: () => string;
  private readonly budgetPk: string;
  private readonly budgetSk: string;

  constructor(config: IsrCreationStoreConfig) {
    if (!config?.ddb) throw invalid('ddb is required');
    if (!config?.tableName) throw invalid('tableName is required');
    if (!Number.isFinite(config.capacityLimit) || config.capacityLimit <= 0) {
      throw invalid('capacityLimit must be > 0');
    }
    // Validate the scope eagerly so a malformed identity never reaches DynamoDB.
    isrCreationScopeCanonical(config.scope);

    this.scope = config.scope;
    this.capacityLimit = config.capacityLimit;
    this.leaseDurationSeconds =
      config.leaseDurationSeconds ??
      ISR_CREATION_DEFAULT_LEASE_DURATION_SECONDS;
    this.ttlGraceSeconds =
      config.ttlGraceSeconds ?? ISR_CREATION_DEFAULT_TTL_GRACE_SECONDS;
    this.maxAttempts = config.maxAttempts ?? ISR_CREATION_DEFAULT_MAX_ATTEMPTS;
    this.now = config.now ?? (() => Math.floor(Date.now() / 1000));
    this.token = config.token ?? (() => randomBytes(16).toString('hex'));

    if (this.leaseDurationSeconds <= 0) {
      throw invalid('leaseDurationSeconds must be > 0');
    }
    if (this.maxAttempts <= 0) throw invalid('maxAttempts must be > 0');
    if (this.ttlGraceSeconds < 0) throw invalid('ttlGraceSeconds must be >= 0');

    const { pk, sk } = isrCreationBudgetKey(config.scope);
    this.budgetPk = pk;
    this.budgetSk = sk;

    const models = defineIsrCreationModels(config.tableName);
    // Bind this store's models to a private registry: registering the fixed model
    // names into a caller-supplied client would let a second store silently
    // rebind this store's reads and transactions to another table.
    this.client = (config.client ?? new TheorydbClient(config.ddb))
      .fork()
      .register(models.budget, models.entry);
  }

  /** The accounting scope this store bounds. */
  getScope(): IsrCreationScope {
    return this.scope;
  }

  /** The configured fleet-wide capacity. */
  getCapacityLimit(): number {
    return this.capacityLimit;
  }

  /**
   * Admits or refuses one creation against the scope's fleet-wide budget.
   *
   * Every attempt reads the entry and budget rows strongly consistently,
   * classifies the snapshot with decideIsrCreation, and then makes the admission
   * one conditional transaction. The transaction, not the read, is the authority:
   * a lost condition means another instance moved the budget, so the attempt
   * re-reads and re-classifies. A refusal writes nothing.
   */
  async acquire(
    input: IsrCreationAcquireInput,
  ): Promise<IsrCreationAcquireResult> {
    const key = isrCreationEntryKey(this.scope, input.cacheKey);
    const nowUnix = this.resolveNowUnix(input);
    const duration = input.leaseDurationSeconds ?? this.leaseDurationSeconds;
    const request: IsrCreationAcquireRequest = {
      ownerId: input.ownerId,
      nowUnix,
      leaseDurationSeconds: duration,
      capacityLimit: this.capacityLimit,
    };

    for (let attempt = 0; attempt < this.maxAttempts; attempt += 1) {
      const snapshot = await this.read(key);
      const decision = decideIsrCreation(request, snapshot);
      if (decision.kind === 'refuse') {
        throw refuse(
          decision.code === '' ? 'isr_creation_contended' : decision.code,
          'isr creation was refused',
          decision.fresh,
        );
      }
      const token =
        decision.tokenSource === 'existing'
          ? decision.existingToken
          : this.token();
      if (decision.createBudget) {
        await this.ensureBudget();
      }
      const applied = await this.applyAcquire(
        key,
        decision,
        request,
        token,
        nowUnix,
      );
      if (!applied) continue;
      const counted =
        (snapshot.budget?.activeEntries ?? 0) +
        (decision.kind === 'admit_new' ? 1 : 0);
      return {
        admitted: true,
        kind: decision.kind,
        leaseToken: token,
        leaseExpiresAt: nowUnix + duration,
        activeEntries: counted,
        fresh: null,
      };
    }
    throw refuse(
      'isr_creation_contended',
      'isr creation accounting stayed contended for the configured attempts',
    );
  }

  /**
   * Publishes a generation under the lease that produced it.
   *
   * Commit never touches the budget: the slot was counted when the lease was
   * admitted, so a commit - including a retried one - can never double count. The
   * write is conditional on the caller still owning a live lease.
   */
  async commit(input: IsrCreationCommitInput): Promise<void> {
    const key = isrCreationEntryKey(this.scope, input.cacheKey);
    if (!input.leaseToken) throw invalid('leaseToken is required');
    if (!input.htmlPointer) throw invalid('htmlPointer is required');
    if (!Number.isFinite(input.generatedAtUnix) || input.generatedAtUnix <= 0) {
      throw invalid('generatedAtUnix must be > 0');
    }
    if (
      !Number.isFinite(input.revalidateSeconds) ||
      input.revalidateSeconds <= 0
    ) {
      throw invalid('revalidateSeconds must be > 0');
    }
    const nowUnix = this.resolveNowUnix(input);
    const freshUntil = input.generatedAtUnix + input.revalidateSeconds;

    try {
      await this.client.transactWrite([
        {
          kind: 'update',
          model: ENTRY_MODEL,
          key,
          updateFn: (builder) => {
            builder.set('schemaVersion', ISR_CREATION_SCHEMA_VERSION);
            builder.set('creationState', ISR_CREATION_STATE_FRESH);
            builder.set('freshUntil', freshUntil);
            builder.set('generatedAt', input.generatedAtUnix);
            builder.set('revalidateSeconds', input.revalidateSeconds);
            builder.set('htmlPointer', input.htmlPointer);
            if (input.contentType !== undefined) {
              builder.set('contentType', input.contentType);
            }
            if (input.statusCode !== undefined) {
              builder.set('statusCode', input.statusCode);
            }
            if (input.etag !== undefined) builder.set('etag', input.etag);
            builder.set('ttl', freshUntil + this.ttlGraceSeconds);
            builder.set('updatedAt', new Date(nowUnix * 1000).toISOString());
            builder
              .condition('creationState', '=', ISR_CREATION_STATE_LEASED)
              .condition('ownerId', '=', input.ownerId)
              .condition('leaseToken', '=', input.leaseToken)
              .condition('leaseExpiresAt', '>', nowUnix)
              .orCondition('creationState', '=', ISR_CREATION_STATE_FRESH)
              .condition('ownerId', '=', input.ownerId)
              .condition('leaseToken', '=', input.leaseToken)
              .condition('generatedAt', '=', input.generatedAtUnix)
              .condition('htmlPointer', '=', input.htmlPointer);
          },
        },
      ]);
      return;
    } catch (err) {
      if (!isLostAttempt(err)) throw err;
    }
    await this.classifyCommit(input, nowUnix);
  }

  /**
   * Frees a held creation slot after a failed or abandoned regeneration.
   *
   * The delete and the budget decrement are one transaction, so a slot is never
   * freed twice. Releasing an absent entry is a no-op success, and releasing a
   * committed entry is a no-op success too: a release never deletes fresh content.
   */
  async release(input: IsrCreationReleaseInput): Promise<void> {
    const key = isrCreationEntryKey(this.scope, input.cacheKey);
    if (!input.ownerId) throw invalid('ownerId is required');
    if (!input.leaseToken) throw invalid('leaseToken is required');
    await this.deleteEntry(
      key,
      input.ownerId,
      input.leaseToken,
      input.cacheKey,
    );
  }

  /** Purges one counted entry and frees its slot in one transaction. */
  async invalidate(cacheKey: string): Promise<void> {
    const key = isrCreationEntryKey(this.scope, cacheKey);
    await this.deleteEntry(key, '', '', cacheKey);
  }

  /** Reads one entry strongly consistently and reports whether it is fresh. */
  async get(
    cacheKey: string,
    nowUnix?: number,
  ): Promise<{ view: IsrCreationEntryView | null; fresh: boolean }> {
    const key = isrCreationEntryKey(this.scope, cacheKey);
    const row = await this.readEntry(key);
    if (!row) return { view: null, fresh: false };
    if (!isrCreationSchemaSupported(row.schemaVersion)) {
      throw refuse(
        'isr_creation_schema_unsupported',
        `entry carries unsupported schema version ${String(row.schemaVersion)}`,
      );
    }
    const view = isrCreationEntryView(row);
    return { view, fresh: isIsrEntryFresh(view, nowUnix ?? this.now()) };
  }

  /** Reads the scope's budget row. A null budget means the scope is unused. */
  async budget(): Promise<IsrCreationBudgetRow | null> {
    return this.readBudget();
  }

  /**
   * Creates or converges the scope's budget row.
   *
   * A scope with no live entries converges to the configured capacity, which is
   * the migration step for changing a cap. A scope with live entries refuses a
   * different capacity rather than reinterpreting a budget other instances are
   * already enforcing; the supported change is a new policy version.
   */
  async ensureScope(): Promise<void> {
    await this.ensureBudget();
  }

  /**
   * Reclaims at most limit expired entries of this scope.
   *
   * Reaping is bounded and cannot delete fresh content: each delete is conditional
   * on the row still being past its own boundary, so a row that was re-leased or
   * re-committed after the query is skipped. Reaping frees accounting slots only;
   * retiring a body stays the consumer's object-lifecycle job.
   */
  async reapExpired(
    nowUnix?: number,
    limit?: number,
  ): Promise<IsrCreationReapResult> {
    const now = nowUnix ?? this.now();
    const batch = limit ?? ISR_CREATION_DEFAULT_REAP_LIMIT;
    if (
      !Number.isFinite(batch) ||
      batch <= 0 ||
      batch > ISR_CREATION_MAX_REAP_LIMIT
    ) {
      throw invalid(
        `reap limit must be within 1..${ISR_CREATION_MAX_REAP_LIMIT}`,
      );
    }

    const leased = await this.queryExpired(
      ISR_CREATION_STATE_LEASED,
      'leaseExpiresAt',
      now,
      batch,
    );
    const fresh = await this.queryExpired(
      ISR_CREATION_STATE_FRESH,
      'freshUntil',
      now,
      batch,
    );

    const result: IsrCreationReapResult = { reaped: 0, skipped: 0 };
    for (const row of [...leased, ...fresh]) {
      if (!isReapableIsrEntry(row, now)) {
        result.skipped += 1;
        continue;
      }
      const reaped = await this.reapOne(row, now);
      if (reaped) result.reaped += 1;
      else result.skipped += 1;
    }
    return result;
  }

  private resolveNowUnix(input: { nowMs?: number; nowUnix?: number }): number {
    if (input.nowUnix !== undefined) return input.nowUnix;
    if (input.nowMs !== undefined) return Math.floor(input.nowMs / 1000);
    return this.now();
  }

  private async readEntry(key: {
    pk: string;
    sk: string;
  }): Promise<IsrCreationEntryRow | null> {
    const item = await this.client.getOrNull(ENTRY_MODEL, key);
    return item ? entryRowFromItem(item) : null;
  }

  private async readBudget(): Promise<IsrCreationBudgetRow | null> {
    const item = await this.client.getOrNull(BUDGET_MODEL, {
      pk: this.budgetPk,
      sk: this.budgetSk,
    });
    return item ? budgetRowFromItem(item) : null;
  }

  private async read(key: {
    pk: string;
    sk: string;
  }): Promise<IsrCreationSnapshot> {
    const entry = await this.readEntry(key);
    const budget = await this.readBudget();
    return { budget, entry };
  }

  private async applyAcquire(
    key: { pk: string; sk: string },
    decision: IsrCreationDecision,
    request: IsrCreationAcquireRequest,
    token: string,
    nowUnix: number,
  ): Promise<boolean> {
    const leaseExpiresAt = nowUnix + request.leaseDurationSeconds;
    const updatedAt = new Date(nowUnix * 1000).toISOString();

    try {
      if (decision.kind === 'admit_new') {
        await this.client.transactWrite([
          {
            kind: 'put',
            model: ENTRY_MODEL,
            ifNotExists: true,
            item: {
              ...key,
              schemaVersion: ISR_CREATION_SCHEMA_VERSION,
              creationState: ISR_CREATION_STATE_LEASED,
              ownerId: request.ownerId,
              leaseToken: token,
              leaseExpiresAt,
              ttl: leaseExpiresAt + this.ttlGraceSeconds,
            },
          },
          {
            kind: 'update',
            model: BUDGET_MODEL,
            key: { pk: this.budgetPk, sk: this.budgetSk },
            updateFn: (builder) => {
              builder.add('activeEntries', 1);
              builder
                .condition('activeEntries', '<', this.capacityLimit)
                .condition('capacityLimit', '=', this.capacityLimit);
            },
          },
        ]);
        return true;
      }

      if (decision.kind === 'admit_takeover') {
        await this.client.transactWrite([
          {
            kind: 'update',
            model: ENTRY_MODEL,
            key,
            updateFn: (builder) => {
              builder.set('schemaVersion', ISR_CREATION_SCHEMA_VERSION);
              builder.set('creationState', ISR_CREATION_STATE_LEASED);
              builder.set('ownerId', request.ownerId);
              builder.set('leaseToken', token);
              builder.set('leaseExpiresAt', leaseExpiresAt);
              builder.set('ttl', leaseExpiresAt + this.ttlGraceSeconds);
              builder.set('updatedAt', updatedAt);
              builder.remove('freshUntil');
              builder.remove('generatedAt');
              builder.remove('revalidateSeconds');
              builder.remove('htmlPointer');
              builder.remove('contentType');
              builder.remove('statusCode');
              builder.remove('etag');
              builder
                .condition('creationState', '=', ISR_CREATION_STATE_LEASED)
                .condition('leaseExpiresAt', '<=', nowUnix)
                .orCondition('creationState', '=', ISR_CREATION_STATE_FRESH)
                .condition('freshUntil', '<=', nowUnix);
            },
          },
        ]);
        return true;
      }

      if (decision.kind === 'renew') {
        await this.client.transactWrite([
          {
            kind: 'update',
            model: ENTRY_MODEL,
            key,
            updateFn: (builder) => {
              builder.set('leaseExpiresAt', leaseExpiresAt);
              builder.set('ttl', leaseExpiresAt + this.ttlGraceSeconds);
              builder.set('updatedAt', updatedAt);
              builder
                .condition('creationState', '=', ISR_CREATION_STATE_LEASED)
                .condition('ownerId', '=', request.ownerId)
                .condition('leaseToken', '=', token)
                .condition('leaseExpiresAt', '>', nowUnix);
            },
          },
        ]);
        return true;
      }

      throw invalid(`unsupported admission kind ${decision.kind}`);
    } catch (err) {
      if (isLostAttempt(err)) return false;
      throw err;
    }
  }

  private async classifyCommit(
    input: IsrCreationCommitInput,
    nowUnix: number,
  ): Promise<void> {
    const key = isrCreationEntryKey(this.scope, input.cacheKey);
    const row = await this.readEntry(key);
    if (!row) throw refuse('isr_creation_not_owner', 'entry is absent');
    if (
      row.creationState === ISR_CREATION_STATE_FRESH &&
      row.ownerId === input.ownerId &&
      row.leaseToken === input.leaseToken &&
      row.htmlPointer === input.htmlPointer &&
      (row.generatedAt ?? 0) === input.generatedAtUnix
    ) {
      // A replayed commit for the generation this lease already published is a
      // success, not a second write.
      return;
    }
    if (row.ownerId !== input.ownerId || row.leaseToken !== input.leaseToken) {
      throw refuse('isr_creation_not_owner', 'lease token is not owned');
    }
    if (
      row.creationState === ISR_CREATION_STATE_LEASED &&
      (row.leaseExpiresAt ?? 0) <= nowUnix
    ) {
      throw refuse('isr_creation_lease_expired', 'lease expired before commit');
    }
    throw refuse('isr_creation_not_owner', 'lease token is not owned');
  }

  private async deleteEntry(
    key: { pk: string; sk: string },
    ownerId: string,
    token: string,
    cacheKey: string,
  ): Promise<void> {
    const release = token !== '';
    const values: Record<string, AttributeValue> = release
      ? {
          ':leased': { S: ISR_CREATION_STATE_LEASED },
          ':owner': { S: ownerId },
          ':token': { S: token },
        }
      : {};
    const condition = release
      ? 'creationState = :leased AND ownerId = :owner AND leaseToken = :token'
      : 'attribute_exists(pk)';

    try {
      await this.client.transactWrite([
        release
          ? {
              kind: 'delete',
              model: ENTRY_MODEL,
              key,
              conditionExpression: condition,
              expressionAttributeValues: values,
            }
          : {
              kind: 'delete',
              model: ENTRY_MODEL,
              key,
              conditionExpression: condition,
            },
        {
          kind: 'update',
          model: BUDGET_MODEL,
          key: { pk: this.budgetPk, sk: this.budgetSk },
          updateFn: (builder) => {
            builder.add('activeEntries', -1);
            builder.condition('activeEntries', '>', 0);
          },
        },
      ]);
      return;
    } catch (err) {
      if (!isLostAttempt(err)) throw err;
    }

    const row = await this.readEntry(key);
    if (!row || row.creationState === ISR_CREATION_STATE_FRESH) {
      // Already gone, or a committed generation: nothing to release, and fresh
      // content is never deleted by a release.
      return;
    }
    if (release && (row.ownerId !== ownerId || row.leaseToken !== token)) {
      throw refuse(
        'isr_creation_not_owner',
        `lease on ${cacheKey} is not owned`,
      );
    }
    throw refuse(
      'isr_creation_contended',
      'isr creation accounting was contended',
    );
  }

  private async queryExpired(
    state: string,
    boundaryAttribute: string,
    nowUnix: number,
    limit: number,
  ): Promise<IsrCreationEntryRow[]> {
    const items = await this.client
      .query(ENTRY_MODEL)
      .partitionKey(this.budgetPk)
      .sortKey('begins_with', 'ENTRY#')
      .filter('creationState', '=', state)
      .filter(boundaryAttribute, '<=', nowUnix)
      .limit(limit)
      .consistentRead()
      .all();
    return items.map(entryRowFromItem);
  }

  private async reapOne(
    row: IsrCreationEntryRow,
    nowUnix: number,
  ): Promise<boolean> {
    try {
      await this.client.transactWrite([
        {
          kind: 'delete',
          model: ENTRY_MODEL,
          key: { pk: row.pk, sk: row.sk },
          conditionExpression:
            '((creationState = :leased AND leaseExpiresAt <= :now) OR (creationState = :fresh AND freshUntil <= :now))',
          expressionAttributeValues: {
            ':leased': { S: ISR_CREATION_STATE_LEASED },
            ':fresh': { S: ISR_CREATION_STATE_FRESH },
            ':now': { N: String(nowUnix) },
          },
        },
        {
          kind: 'update',
          model: BUDGET_MODEL,
          key: { pk: this.budgetPk, sk: this.budgetSk },
          updateFn: (builder) => {
            builder.add('activeEntries', -1);
            builder.condition('activeEntries', '>', 0);
          },
        },
      ]);
      return true;
    } catch (err) {
      if (isLostAttempt(err)) return false;
      throw err;
    }
  }

  private async ensureBudget(): Promise<void> {
    const nowUnix = this.now();
    const updatedAt = new Date(nowUnix * 1000).toISOString();
    try {
      await this.client.transactWrite([
        {
          kind: 'put',
          model: BUDGET_MODEL,
          ifNotExists: true,
          item: {
            pk: this.budgetPk,
            sk: this.budgetSk,
            schemaVersion: ISR_CREATION_SCHEMA_VERSION,
            capacityLimit: this.capacityLimit,
            activeEntries: 0,
          },
        },
      ]);
      return;
    } catch (err) {
      if (!isLostAttempt(err)) throw err;
    }

    const stored = await this.readBudget();
    if (!stored) {
      throw refuse(
        'isr_creation_contended',
        'budget row is absent after a conflict',
      );
    }
    if (!isrCreationSchemaSupported(stored.schemaVersion)) {
      throw refuse(
        'isr_creation_schema_unsupported',
        `budget carries unsupported schema version ${String(stored.schemaVersion)}`,
      );
    }
    if (stored.capacityLimit === this.capacityLimit) return;
    if (stored.activeEntries !== 0) {
      throw refuse(
        'isr_creation_capacity_config_mismatch',
        `stored capacity ${stored.capacityLimit} differs from configured capacity ${this.capacityLimit}`,
      );
    }
    try {
      await this.client.transactWrite([
        {
          kind: 'update',
          model: BUDGET_MODEL,
          key: { pk: this.budgetPk, sk: this.budgetSk },
          updateFn: (builder) => {
            builder.set('capacityLimit', this.capacityLimit);
            builder.set('updatedAt', updatedAt);
            builder
              .condition('activeEntries', '=', 0)
              .condition('capacityLimit', '=', stored.capacityLimit);
          },
        },
      ]);
    } catch (err) {
      if (isLostAttempt(err)) {
        throw refuse(
          'isr_creation_capacity_config_mismatch',
          'the budget changed while the capacity was being converged',
        );
      }
      throw err;
    }
  }
}

/** Creates the fleet-wide ISR creation accounting store of one scope. */
export function createIsrCreationStore(
  config: IsrCreationStoreConfig,
): IsrCreationStore {
  return new IsrCreationStore(config);
}
