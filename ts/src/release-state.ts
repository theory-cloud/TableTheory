import type { TheorydbClient } from './client.js';
import { TheorydbError } from './errors.js';

const DEFAULT_VERSION_ATTRIBUTE = 'version';
const RFC3339_RE =
  /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})$/;
const PROVENANCE_KEYS = new Set([
  'mode',
  'system',
  'kind',
  'ref',
  'commit_sha',
  'observed_at',
  'recorded_at',
  'import_run_id',
  'digest',
  'evidence',
]);
const EVIDENCE_KEYS = new Set([
  'kind',
  'source',
  'ref',
  'observed_at',
  'digest',
]);
const CONFIDENCE_KEYS = new Set(['level', 'reasons']);
const PROVENANCE_MODES = new Set(['native', 'imported', 'inferred']);

/**
 * Input for a release-state registry transition. The actual-state update and
 * event-history append are committed through one DynamoDB transaction by the
 * supplied TableTheory client.
 *
 * External side effects such as Lambda alias flips or CodePipeline executions
 * are intentionally outside this helper's atomicity boundary. Callers should
 * pair those side effects with explicit retry/reconciliation/outbox behavior.
 */
export interface ReleaseStateTransitionInput {
  actualModel: string;
  actualKey: Record<string, unknown>;
  set: Record<string, unknown>;
  eventModel: string;
  eventItem: Record<string, unknown>;
  /**
   * Optional immutable write-once outbox row created in the same transaction as
   * the actual-state update and event append. Provide `outboxModel` and
   * `outboxItem` together.
   */
  outboxModel?: string;
  outboxItem?: Record<string, unknown>;
  expectedVersion?: number;
  versionAttribute?: string;
  /**
   * Declares which event-history attributes must equal a value from the
   * authorizing transition. Keys are event attribute names; values are one of
   * `set:<field>`, `actual:<field>`, or `nextVersion`. A bound attribute that is
   * missing from the event row, or that disagrees with the transition, is
   * rejected before anything is submitted.
   */
  eventBinding?: Record<string, string>;
  /**
   * The same contract for the outbox row. Outbox rows also inherit the generic
   * same-name partition-key binding.
   */
  outboxBinding?: Record<string, string>;
}

/**
 * Transactionally update the release-state actual row and append one immutable
 * event-history row.
 */
export async function transitionReleaseState(
  client: TheorydbClient,
  input: ReleaseStateTransitionInput,
): Promise<void> {
  validateTransitionInput(client, input);
  const versionAttribute = input.versionAttribute ?? DEFAULT_VERSION_ATTRIBUTE;
  const outbox =
    input.outboxItem !== undefined && input.outboxModel !== undefined
      ? {
          kind: 'put' as const,
          model: input.outboxModel,
          item: input.outboxItem,
          ifNotExists: true,
        }
      : undefined;

  await client.transactWrite([
    {
      kind: 'update',
      model: input.actualModel,
      key: input.actualKey,
      updateFn: (builder) => {
        for (const [field, value] of Object.entries(input.set)) {
          builder.set(field, value);
        }
        builder.add(versionAttribute, 1);
        // Validation has already refused a transition without an expected
        // version, so the optimistic lock is always applied.
        builder.conditionVersion(input.expectedVersion as number);
      },
    },
    {
      kind: 'put',
      model: input.eventModel,
      item: input.eventItem,
      ifNotExists: true,
    },
    ...(outbox ? [outbox] : []),
  ]);
}

function validateTransitionInput(
  client: TheorydbClient,
  input: ReleaseStateTransitionInput,
): void {
  if (!client) {
    throw new TheorydbError(
      'ErrInvalidModel',
      'release-state client is required',
    );
  }
  if (!input.actualModel) {
    throw new TheorydbError(
      'ErrInvalidModel',
      'release-state actualModel is required',
    );
  }
  if (!input.eventModel) {
    throw new TheorydbError(
      'ErrInvalidModel',
      'release-state eventModel is required',
    );
  }
  if (Object.keys(input.actualKey).length === 0) {
    throw new TheorydbError(
      'ErrInvalidModel',
      'release-state actualKey is required',
    );
  }
  if (Object.keys(input.eventItem).length === 0) {
    throw new TheorydbError(
      'ErrInvalidModel',
      'release-state eventItem is required',
    );
  }
  if (Object.keys(input.set).length === 0) {
    throw new TheorydbError(
      'ErrInvalidOperator',
      'release-state transition set is required',
    );
  }

  const versionAttribute = input.versionAttribute ?? DEFAULT_VERSION_ATTRIBUTE;
  if (Object.hasOwn(input.set, versionAttribute)) {
    throw new TheorydbError(
      'ErrInvalidModel',
      'release-state transition set must not mutate version directly',
    );
  }
  const modelVersion = client
    .modelSchema(input.actualModel)
    .attributes.find((attribute) =>
      attribute.roles?.includes('version'),
    )?.attribute;
  if (modelVersion === undefined) {
    invalidModel(
      `release-state actual model ${input.actualModel} has no version role to lock on`,
    );
  }
  if (versionAttribute !== modelVersion) {
    invalidModel(
      `release-state versionAttribute ${versionAttribute} does not match model version role ${modelVersion}`,
    );
  }
  if ((input.outboxModel === undefined) !== (input.outboxItem === undefined)) {
    invalidModel(
      'release-state outboxModel and outboxItem must be provided together',
    );
  }
  if (
    input.outboxItem !== undefined &&
    Object.keys(input.outboxItem).length === 0
  ) {
    invalidModel('release-state outboxItem is required');
  }

  validateEventBindsToActual(client, input);
  validateEventAndOutboxBindings(client, input);

  // Last, so every other input error keeps its own diagnosis: a release-state
  // transition is optimistically locked, and a caller that supplies no
  // expected version is asking for an unconditional write. Reaching here means
  // the input is otherwise well formed, so this is the only remaining reason to
  // refuse it.
  if (input.expectedVersion === undefined) {
    throw new TheorydbError(
      'ErrInvalidOperator',
      'release-state expectedVersion is required: an optimistic transition is locked to the version it read',
    );
  }
}

/**
 * Rejects an event whose canonical partition-key identity does not match the
 * actual-state row the transition updates, so an event can only ever describe
 * the exact release row that changed.
 */
function validateEventBindsToActual(
  client: TheorydbClient,
  input: ReleaseStateTransitionInput,
): void {
  const actualPartition = client.modelSchema(input.actualModel).keys.partition
    .attribute;
  const eventPartition = client.modelSchema(input.eventModel).keys.partition
    .attribute;
  const actualValue = input.actualKey[actualPartition];
  if (actualValue === undefined) {
    invalidModel(
      `release-state actualKey is missing partition key ${actualPartition}`,
    );
  }
  const eventValue = input.eventItem[eventPartition];
  if (eventValue === undefined) {
    invalidModel(
      `release-state eventItem is missing partition key ${eventPartition}`,
    );
  }
  if (
    actualPartition !== eventPartition ||
    !sameKeyValue(actualValue, eventValue)
  ) {
    invalidModel(
      `release-state event partition ${eventPartition} does not match actual row partition ${actualPartition}`,
    );
  }
}

function sameKeyValue(left: unknown, right: unknown): boolean {
  if (left === right) return true;
  if (left instanceof Uint8Array && right instanceof Uint8Array) {
    if (left.length !== right.length) return false;
    return left.every((byte, index) => byte === right[index]);
  }
  return false;
}

const BINDING_SET_PREFIX = 'set:';
const BINDING_ACTUAL_PREFIX = 'actual:';
const BINDING_NEXT_VERSION = 'nextVersion';

type BindingKind = 'event' | 'outbox';

/**
 * Enforces the generically knowable identity checks plus any caller-declared
 * field bindings, so an event or outbox row can only describe the transition
 * that authorized it.
 */
function validateEventAndOutboxBindings(
  client: TheorydbClient,
  input: ReleaseStateTransitionInput,
): void {
  validateDeclaredBindings('event', input.eventItem, input.eventBinding, input);

  const hasOutboxBindings =
    input.outboxBinding !== undefined &&
    Object.keys(input.outboxBinding).length > 0;
  if (input.outboxModel === undefined || input.outboxItem === undefined) {
    if (hasOutboxBindings) {
      invalidModel('release-state outbox binding requires an outbox row');
    }
    return;
  }

  validateSharedPartition(client, input, input.outboxModel, input.outboxItem);
  validateDeclaredBindings(
    'outbox',
    input.outboxItem,
    input.outboxBinding,
    input,
  );
}

/**
 * A shared single-table shape puts the outbox row in the same release
 * partition as the actual row. When both models name the partition key the
 * same way, a mismatch cannot describe the same release.
 */
function validateSharedPartition(
  client: TheorydbClient,
  input: ReleaseStateTransitionInput,
  outboxModel: string,
  outboxItem: Record<string, unknown>,
): void {
  const actualPartition = client.modelSchema(input.actualModel).keys.partition
    .attribute;
  const outboxPartition =
    client.modelSchema(outboxModel).keys.partition.attribute;
  if (actualPartition !== outboxPartition) return;

  const actualValue = input.actualKey[actualPartition];
  const outboxValue = outboxItem[outboxPartition];
  if (outboxValue === undefined || !sameKeyValue(actualValue, outboxValue)) {
    invalidModel(
      `release-state outbox release partition ${outboxPartition} does not match actual row partition ${actualPartition}`,
    );
  }
}

function validateDeclaredBindings(
  kind: BindingKind,
  item: Record<string, unknown>,
  bindings: Record<string, string> | undefined,
  input: ReleaseStateTransitionInput,
): void {
  if (bindings === undefined) return;

  for (const [attribute, source] of Object.entries(bindings)) {
    const resolved = resolveBindingSource(source, input);
    if (!resolved.ok) {
      invalidModel(
        `release-state ${kind} binding for "${attribute}": ${resolved.reason}`,
      );
    }
    if (!Object.hasOwn(item, attribute)) {
      invalidModel(
        `release-state ${kind} row is missing bound attribute "${attribute}"`,
      );
    }
    if (!bindingValuesEqual(resolved.value, item[attribute])) {
      invalidModel(
        `release-state ${kind} attribute "${attribute}" does not match its authorizing transition value`,
      );
    }
  }
}

type ResolvedBinding =
  { ok: true; value: unknown } | { ok: false; reason: string };

function resolveBindingSource(
  source: string,
  input: ReleaseStateTransitionInput,
): ResolvedBinding {
  const trimmed = source.trim();
  if (trimmed === BINDING_NEXT_VERSION) {
    if (input.expectedVersion === undefined) {
      return { ok: false, reason: 'nextVersion requires expectedVersion' };
    }
    return { ok: true, value: exactNextVersion(input.expectedVersion) };
  }
  if (trimmed.startsWith(BINDING_SET_PREFIX)) {
    const name = trimmed.slice(BINDING_SET_PREFIX.length).trim();
    if (!Object.hasOwn(input.set, name)) {
      return {
        ok: false,
        reason: `set field "${name}" is not part of the transition`,
      };
    }
    return { ok: true, value: input.set[name] };
  }
  if (trimmed.startsWith(BINDING_ACTUAL_PREFIX)) {
    const name = trimmed.slice(BINDING_ACTUAL_PREFIX.length).trim();
    if (!Object.hasOwn(input.actualKey, name)) {
      return {
        ok: false,
        reason: `actual field "${name}" does not exist`,
      };
    }
    return { ok: true, value: input.actualKey[name] };
  }
  return { ok: false, reason: `unsupported binding source "${source}"` };
}

// exactNextVersion computes expectedVersion + 1 without binary64 rounding. At
// 2^53 and above a JavaScript number steps by 2, so the next integer is
// computed with bigint and only returned as a number when it is safe.
function exactNextVersion(expectedVersion: number): ExactNumber {
  const next = expectedVersion + 1;
  if (Number.isSafeInteger(next)) return next;
  if (Number.isInteger(expectedVersion)) return BigInt(expectedVersion) + 1n;
  return next;
}

// bindingValuesEqual compares a bound row value with the value the authorizing
// transition supplies. Equality is type-directed: strings compare lexically
// and never satisfy numbers, while numbers and bigints compare as exact
// integer values. No value is coerced through Number(), so adjacent integers
// above 2^53 remain distinct.
function bindingValuesEqual(left: unknown, right: unknown): boolean {
  if (left === right) return true;

  const leftNumber = exactNumericBindingValue(left);
  const rightNumber = exactNumericBindingValue(right);
  if (leftNumber !== undefined || rightNumber !== undefined) {
    return (
      leftNumber !== undefined &&
      rightNumber !== undefined &&
      exactNumbersEqual(leftNumber, rightNumber)
    );
  }

  if (Array.isArray(left) && Array.isArray(right)) {
    if (left.length !== right.length) return false;
    return left.every((value, index) =>
      bindingValuesEqual(value, right[index]),
    );
  }

  if (isRecord(left) && isRecord(right)) {
    const leftKeys = Object.keys(left);
    if (leftKeys.length !== Object.keys(right).length) return false;
    return leftKeys.every(
      (key) =>
        Object.hasOwn(right, key) && bindingValuesEqual(left[key], right[key]),
    );
  }

  return false;
}

type ExactNumber = number | bigint;

function exactNumericBindingValue(value: unknown): ExactNumber | undefined {
  if (typeof value === 'number') {
    return Number.isFinite(value) ? value : undefined;
  }
  if (typeof value === 'bigint') return value;
  // Numeric string coercion is deliberately not applied: "007" must not
  // satisfy nextVersion=7, or a string-typed version could erode the binding.
  return undefined;
}

function exactNumbersEqual(left: ExactNumber, right: ExactNumber): boolean {
  if (typeof left === 'number' && typeof right === 'number') {
    return left === right;
  }
  if (typeof left === 'bigint' && typeof right === 'bigint') {
    return left === right;
  }
  if (typeof left === 'number') {
    return (
      typeof right === 'bigint' &&
      Number.isInteger(left) &&
      BigInt(left) === right
    );
  }
  return (
    typeof right === 'number' &&
    Number.isInteger(right) &&
    BigInt(right) === left
  );
}

/**
 * Validate deterministic provenance/confidence metadata for a
 * deploy-authoritative release-state actual row.
 *
 * Ambiguous/conflicting or low-confidence evidence is rejected so it cannot be
 * persisted as deploy authority. Preserve that evidence as separate immutable
 * visibility/event records instead.
 */
export function validateDeployAuthorityMetadata(
  item: Record<string, unknown>,
): void {
  const hasProvenance = Object.hasOwn(item, 'provenance');
  const hasConfidence = Object.hasOwn(item, 'confidence');
  if (!hasProvenance && !hasConfidence) return;
  if (!hasProvenance || !hasConfidence) {
    invalidModel('provenance and confidence must be provided together');
  }

  const provenance = recordValue(item.provenance, 'provenance');
  const confidence = recordValue(item.confidence, 'confidence');
  validateAllowedKeys('provenance', provenance, PROVENANCE_KEYS);
  validateAllowedKeys('confidence', confidence, CONFIDENCE_KEYS);
  validateProvenanceShape(provenance);

  const { reason, authority } = deriveDeployAuthority(provenance);
  validateProvenanceEvidenceAlignment(provenance, authority);
  validateConfidence(confidence, reason);
}

/**
 * Requires the top-level provenance identity to describe the same artifact as
 * the evidence entry that grants deploy authority. Unrelated evidence must not
 * bless a different top-level artifact.
 */
function validateProvenanceEvidenceAlignment(
  provenance: Record<string, unknown>,
  authority: Record<string, unknown>,
): void {
  const kind = requiredString(provenance, 'kind');
  const system = requiredString(provenance, 'system');
  const ref = requiredString(provenance, 'ref');
  const authorityDigest =
    typeof authority.digest === 'string' ? authority.digest : '';
  if (
    kind !== requiredString(authority, 'kind') ||
    system !== requiredString(authority, 'source') ||
    ref !== requiredString(authority, 'ref')
  ) {
    rejected(
      'provenance identity does not match the deploy authority evidence',
    );
  }
  if (Object.hasOwn(provenance, 'digest')) {
    const digest = evidenceDigest(provenance);
    if (digest === '' || digest !== authorityDigest) {
      rejected(
        'provenance digest does not match the deploy authority evidence',
      );
    }
  }
}

function validateProvenanceShape(provenance: Record<string, unknown>): void {
  const mode = requiredString(provenance, 'mode');
  if (!PROVENANCE_MODES.has(mode)) {
    invalidModel(`unsupported provenance.mode: ${mode}`);
  }
  for (const key of ['system', 'kind', 'ref']) {
    requiredString(provenance, key);
  }
  for (const key of ['observed_at', 'recorded_at']) {
    validateRfc3339(key, requiredString(provenance, key));
  }
  for (const key of ['commit_sha', 'import_run_id', 'digest']) {
    if (Object.hasOwn(provenance, key) && typeof provenance[key] !== 'string') {
      invalidModel(`provenance.${key} must be a string`);
    }
  }
}

function deriveDeployAuthority(provenance: Record<string, unknown>): {
  reason: string;
  authority: Record<string, unknown>;
} {
  const evidence = evidenceValues(provenance.evidence);
  if (evidence.length === 0) {
    rejected('deploy authority requires evidence');
  }

  let signature: string | undefined;
  let first: Record<string, unknown> | undefined;
  for (const entry of evidence) {
    validateAllowedKeys('provenance.evidence', entry, EVIDENCE_KEYS);
    const kind = requiredString(entry, 'kind');
    const source = requiredString(entry, 'source');
    const ref = requiredString(entry, 'ref');
    validateRfc3339(
      'evidence.observed_at',
      requiredString(entry, 'observed_at'),
    );

    const currentSignature = `${kind}|${source}|${ref}|${evidenceDigest(entry)}`;
    if (signature === undefined) {
      signature = currentSignature;
      first = entry;
      continue;
    }
    if (signature !== currentSignature) {
      rejected('conflicting deploy authority evidence');
    }
  }

  if (!first) rejected('deploy authority requires evidence');
  const kind = requiredString(first, 'kind');
  const source = requiredString(first, 'source');
  return { reason: authorityReason(kind, source), authority: first };
}

function evidenceDigest(entry: Record<string, unknown>): string {
  if (!Object.hasOwn(entry, 'digest')) return '';
  if (typeof entry.digest !== 'string') {
    invalidModel('evidence.digest must be a string');
  }
  return entry.digest;
}

function authorityReason(kind: string, source: string): string {
  if (kind === 'operator_command' && source === 'release-control-plane') {
    return 'operator_command_authority';
  }
  if (kind === 'factory_batch_manifest' && source === 'partner-factory') {
    return 'unique_factory_manifest_match';
  }
  if (kind === 'codepipeline_execution' && source === 'service-ci') {
    return 'codepipeline_execution_authority';
  }
  if (kind === 'submodule_pin' && source === 'service-ci') {
    return 'unique_submodule_pin_match';
  }
  rejected(`unsupported deploy authority evidence: ${source}/${kind}`);
}

function validateConfidence(
  confidence: Record<string, unknown>,
  expectedReason: string,
): void {
  const level = requiredString(confidence, 'level');
  if (level !== 'high') {
    rejected(`${level} confidence cannot authorize deploy state`);
  }
  const reasons = stringArrayValue(confidence.reasons);
  if (reasons.length !== 1 || reasons[0] !== expectedReason) {
    rejected('confidence reasons do not match deterministic authority');
  }
}

function validateAllowedKeys(
  label: string,
  record: Record<string, unknown>,
  allowed: ReadonlySet<string>,
): void {
  for (const key of Object.keys(record)) {
    if (!allowed.has(key)) {
      invalidModel(`unsupported ${label} key: ${key}`);
    }
  }
}

function requiredString(record: Record<string, unknown>, key: string): string {
  const value = record[key];
  if (typeof value !== 'string' || value.length === 0) {
    invalidModel(`${key} must be a non-empty string`);
  }
  return value;
}

function validateRfc3339(label: string, value: string): void {
  if (!RFC3339_RE.test(value) || Number.isNaN(Date.parse(value))) {
    invalidModel(`${label} must be RFC3339`);
  }
}

function recordValue(value: unknown, label: string): Record<string, unknown> {
  if (!isRecord(value)) invalidModel(`${label} must be an object`);
  return value;
}

function evidenceValues(value: unknown): Array<Record<string, unknown>> {
  if (!Array.isArray(value)) {
    invalidModel('provenance.evidence must be an array');
  }
  return value.map((entry) => recordValue(entry, 'provenance.evidence entry'));
}

function stringArrayValue(value: unknown): string[] {
  if (!Array.isArray(value)) {
    invalidModel('confidence.reasons must be a string array');
  }
  return value.map((entry) => {
    if (typeof entry !== 'string' || entry.length === 0) {
      invalidModel('confidence.reasons must contain strings');
    }
    return entry;
  });
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function invalidModel(message: string): never {
  throw new TheorydbError('ErrInvalidModel', message);
}

function rejected(message: string): never {
  throw new TheorydbError('ErrRejectedDeployAuthorityEvidence', message);
}
