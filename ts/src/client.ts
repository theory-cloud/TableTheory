import {
  type AttributeValue,
  BatchGetItemCommand,
  BatchWriteItemCommand,
  DeleteItemCommand,
  DynamoDBClient,
  GetItemCommand,
  PutItemCommand,
  TransactGetItemsCommand,
  TransactWriteItemsCommand,
  UpdateItemCommand,
  type ConditionCheck,
  type Delete,
  type Put,
  type TransactGetItem,
  type Update,
  type TransactWriteItem,
  type WriteRequest,
} from '@aws-sdk/client-dynamodb';

import {
  chunk,
  sleep,
  type BatchGetResult,
  type BatchWriteResult,
  type RetryOptions,
} from './batch.js';
import {
  advanceAttribute,
  incrementAttribute,
  type AdvanceResult,
} from './atomic.js';
import {
  mapDynamoError,
  type DynamoErrorMappingOptions,
} from './dynamo-error.js';
import { hasTheorydbErrorCode, TheorydbError } from './errors.js';
import type {
  InferModelItemForMode,
  Model,
  ModelSchema,
  NumberUnmarshalMode,
} from './model.js';
import type { SendOptions } from './send-options.js';
import {
  applyLifecycleAttributes,
  assertKnownAttributes,
  isEmptyAttribute,
  marshalKey,
  marshalPutItem,
  marshalScalar,
  nowRfc3339Nano,
  unmarshalItem,
  type UnmarshalOptions,
} from './marshal.js';
import {
  resolveStoredCreatedAt,
  resolveStoredCreatedAtBatch,
} from './lifecycle.js';
import { QueryBuilder, ScanBuilder } from './query.js';
import type {
  TransactAction,
  TransactGetAction,
  TransactModelUpdate,
} from './transaction.js';
import { UpdateBuilder } from './update-builder.js';
import {
  decryptItemAttributes,
  encryptAttributeValue,
  marshalPutItemEncrypted,
  modelHasEncryptedAttributes,
  recordBindingFromKey,
  type EncryptionProvider,
} from './encryption.js';
import {
  assertMutableWritePolicy,
  assertProtectedFieldsCanMutate,
  assertRawUpdateExpressionAllowed,
  isWriteOnceModel,
  type WritePolicyOptions,
} from './write-policy.js';

export interface TheorydbClientOptions<
  TNumberMode extends NumberUnmarshalMode = NumberUnmarshalMode,
> {
  encryption?: EncryptionProvider;
  now?: () => string;
  sendOptions?: SendOptions;
  /**
   * When true, item images are stripped from the cause retained on a mapped
   * error: `CancellationReasons[].Item` and the `Item` a
   * `ConditionalCheckFailedException` carries. Off by default, so a client that
   * does not set it retains exactly what it does today. The error's own typed
   * surface (`code`, `codes`, `message`, `cancellationReasons`) never carries
   * item data either way; see `safeErrorFields` for the safe logging surface.
   */
  redactItemImages?: boolean;
  /**
   * Controls how DynamoDB N/NS values are unmarshaled.
   *
   * The default, 'string', returns canonical DynamoDB decimal strings so reads
   * are precision-safe for integers outside the safe range and high-precision
   * decimals. Use 'number' only when lossy JavaScript Number conversion is
   * acceptable for a specific client.
   *
   * The value is also the client's declared number mode: passing 'number'
   * constructs a `TheorydbClient<'number'>`, so typed model reads declare N and
   * NS values as numbers exactly when the runtime produces numbers. Passing
   * 'string', or omitting the option, constructs a `TheorydbClient<'string'>`.
   */
  numberUnmarshalMode?: TNumberMode;
}

/**
 * Requires the option that selects a non-default number mode.
 *
 * The declared mode is only truthful when the option that sets it is present, so
 * a `TheorydbClient<'number'>` cannot be handed an options object that omits the
 * option or contradicts it. The default mode stays omissible. Without this,
 * `{}` or `{ numberUnmarshalMode: 'string' }` next to a number declaration would
 * type-check while the client ran in string mode.
 *
 * TypeScript cannot reject an explicit type argument on a one-argument
 * construction, so `new TheorydbClient<'number'>(ddb)` still compiles; that form
 * is not part of the supported surface. Pass the option and let the constructor
 * infer the mode.
 */
type NumberModeOption<N extends NumberUnmarshalMode> = N extends 'number'
  ? { numberUnmarshalMode: 'number' }
  : { numberUnmarshalMode?: N };

type ModelKey<TItem extends Record<string, unknown>> = Partial<TItem>;
type ModelField<TItem extends Record<string, unknown>> = Extract<
  keyof TItem,
  string
>;

export class ModelRepository<
  TItem extends Record<string, unknown> = Record<string, unknown>,
> {
  constructor(
    private readonly client: TheorydbClient<NumberUnmarshalMode>,
    private readonly modelDef: Model<TItem>,
  ) {}

  create(item: TItem, opts: { ifNotExists?: boolean } = {}): Promise<void> {
    return this.client.create(this.modelDef.name, item, opts);
  }

  save(item: TItem): Promise<void> {
    return this.client.save(this.modelDef.name, item);
  }

  async get(key: ModelKey<TItem>): Promise<TItem> {
    return (await this.client.get(this.modelDef.name, key)) as TItem;
  }

  async getOrNull(key: ModelKey<TItem>): Promise<TItem | null> {
    return (await this.client.getOrNull(
      this.modelDef.name,
      key,
    )) as TItem | null;
  }

  update(
    item: TItem,
    fields: readonly ModelField<TItem>[],
    opts: WritePolicyOptions = {},
  ): Promise<void> {
    return this.client.update(this.modelDef.name, item, [...fields], opts);
  }

  delete(key: ModelKey<TItem>): Promise<void> {
    return this.client.delete(this.modelDef.name, key);
  }

  async batchGet(
    keys: Array<ModelKey<TItem>>,
    opts: RetryOptions & { consistentRead?: boolean } = {},
  ): Promise<BatchGetResult<TItem>> {
    const result = await this.client.batchGet(this.modelDef.name, keys, opts);
    return result as BatchGetResult<TItem>;
  }

  batchWrite(
    req: {
      puts?: TItem[];
      deletes?: Array<ModelKey<TItem>>;
    },
    opts: RetryOptions = {},
  ): Promise<BatchWriteResult> {
    return this.client.batchWrite(this.modelDef.name, req, opts);
  }

  query(): QueryBuilder<TItem> {
    return this.client.query(this.modelDef.name) as QueryBuilder<TItem>;
  }

  scan(): ScanBuilder<TItem> {
    return this.client.scan(this.modelDef.name) as ScanBuilder<TItem>;
  }

  updateBuilder(key: ModelKey<TItem>): UpdateBuilder {
    return this.client.updateBuilder(this.modelDef.name, key);
  }

  /**
   * Atomically add `by` to `attribute` and return the value the write produced.
   *
   * One UpdateItem with ADD, so concurrent increments cannot lose each other,
   * and an absent attribute is a counter at zero.
   */
  increment(key: ModelKey<TItem>, attribute: string, by = 1): Promise<number> {
    return this.client.increment(this.modelDef.name, key, attribute, by);
  }

  /**
   * Move `attribute` to `value` only when that moves it forward. A value that
   * would not move it reports `advanced: false` instead of failing.
   */
  advance(
    key: ModelKey<TItem>,
    attribute: string,
    value: number,
  ): Promise<AdvanceResult> {
    return this.client.advance(this.modelDef.name, key, attribute, value);
  }
}

export class TheorydbClient<
  TNumberMode extends NumberUnmarshalMode = 'string',
> {
  private readonly models = new Map<string, Model>();
  private encryption: EncryptionProvider | undefined;
  private readonly now: () => string;
  private readonly sendOptions: SendOptions | undefined;
  private readonly unmarshalOptions: UnmarshalOptions;
  private readonly redactItemImages: boolean;
  /**
   * The number mode this client is declared with, defaulted the same way the
   * constructor defaults it.
   *
   * The field is deliberately typed with the class parameter rather than the
   * widened `NumberUnmarshalMode`, so a `TheorydbClient<'string'>` is not
   * assignable where a `TheorydbClient<'number'>` is required. A declared mode
   * therefore has to match the option that produced it instead of resolving to
   * the recursive structural comparison, which would accept either side.
   */
  private readonly numberMode: TNumberMode;

  constructor(
    private readonly ddb: DynamoDBClient,
    opts: TheorydbClientOptions<TNumberMode> &
      NumberModeOption<TNumberMode> = {} as never,
  ) {
    const configured = (opts as { numberUnmarshalMode?: TNumberMode })
      .numberUnmarshalMode;
    this.encryption = opts.encryption;
    this.now = opts.now ?? (() => nowRfc3339Nano());
    this.sendOptions = opts.sendOptions;
    this.numberMode = (configured ?? 'string') as TNumberMode;
    this.unmarshalOptions = {
      numberMode: this.numberMode,
    };
    this.redactItemImages = opts.redactItemImages ?? false;
  }

  /**
   * Builds a derived client that keeps this client's declared number mode.
   *
   * The constructor narrows its mode option to the declared type parameter, and
   * every derived client copies the mode it was constructed with, so the cast
   * here is the single place the stored mode and the type parameter are
   * asserted to be the same value.
   */
  private static derive<T extends NumberUnmarshalMode>(
    ddb: DynamoDBClient,
    opts: TheorydbClientOptions<T>,
  ): TheorydbClient<T> {
    return new TheorydbClient<T>(ddb, opts as never);
  }

  /**
   * Maps an SDK error to the typed TableTheory error, applying this client's
   * configured cause redaction. Every client write/read path funnels through
   * here so the option is honored uniformly.
   */
  private mapError(
    err: unknown,
    options: DynamoErrorMappingOptions = {},
  ): unknown {
    return mapDynamoError(err, {
      ...options,
      redactItemImages: this.redactItemImages,
    });
  }

  withEncryption(provider: EncryptionProvider): this {
    this.encryption = provider;
    return this;
  }

  withSendOptions(sendOptions?: SendOptions): TheorydbClient<TNumberMode> {
    const next = TheorydbClient.derive<TNumberMode>(this.ddb, {
      now: this.now,
      ...(this.encryption ? { encryption: this.encryption } : {}),
      ...(sendOptions ? { sendOptions } : {}),
      numberUnmarshalMode: this.numberMode,
      redactItemImages: this.redactItemImages,
    });
    next.register(...this.models.values());
    return next;
  }

  withDynamoDBClient(ddb: DynamoDBClient): TheorydbClient<TNumberMode> {
    const next = TheorydbClient.derive<TNumberMode>(ddb, {
      now: this.now,
      ...(this.encryption ? { encryption: this.encryption } : {}),
      ...(this.sendOptions ? { sendOptions: this.sendOptions } : {}),
      numberUnmarshalMode: this.numberMode,
      redactItemImages: this.redactItemImages,
    });
    next.register(...this.models.values());
    return next;
  }

  register(...models: Model[]): this {
    for (const model of models) {
      this.models.set(model.name, model);
    }
    return this;
  }

  /**
   * Returns a new client with the same configuration as this one and its own
   * empty model registry.
   *
   * `register()` writes into a registry keyed by model name. A component that
   * registers fixed model names into a caller-owned client therefore rebinds
   * any earlier component that registered the same names against a different
   * table. `fork()` lets such a component hold a private binding while still
   * inheriting the caller's encryption provider, clock, send options,
   * number-unmarshal mode, and item-image redaction instead of mutating the
   * shared registry.
   */
  fork(): TheorydbClient<TNumberMode> {
    return TheorydbClient.derive<TNumberMode>(this.ddb, {
      now: this.now,
      ...(this.encryption ? { encryption: this.encryption } : {}),
      ...(this.sendOptions ? { sendOptions: this.sendOptions } : {}),
      numberUnmarshalMode: this.numberMode,
      redactItemImages: this.redactItemImages,
    });
  }

  model<M extends Model>(
    model: M,
  ): ModelRepository<InferModelItemForMode<M, TNumberMode>>;
  model(modelName: string): ModelRepository<Record<string, unknown>>;
  model(modelOrName: string | Model): ModelRepository<Record<string, unknown>> {
    const model =
      typeof modelOrName === 'string'
        ? this.requireModel(modelOrName)
        : this.register(modelOrName).requireModel(modelOrName.name);
    return new ModelRepository(this, model);
  }

  /**
   * Returns the registered schema for a model name.
   *
   * Release-state transition helpers use this to bind an appended event to the
   * exact actual row it describes before any transaction is submitted.
   */
  modelSchema(modelName: string): Readonly<ModelSchema> {
    return this.requireModel(modelName).schema;
  }

  private requireModel(name: string): Model {
    const model = this.models.get(name);
    if (!model)
      throw new TheorydbError('ErrInvalidModel', `Unknown model: ${name}`);
    return model;
  }

  private requireEncryption(model: Model): EncryptionProvider {
    const provider = this.encryption;
    if (!provider) {
      throw new TheorydbError(
        'ErrEncryptionNotConfigured',
        `Encryption is required for model: ${model.name}`,
      );
    }
    return provider;
  }

  async create(
    modelName: string,
    item: Record<string, unknown>,
    opts: { ifNotExists?: boolean } = {},
  ): Promise<void> {
    const model = this.requireModel(modelName);
    // An encrypted model with no provider is refused before any request, so the
    // creation-time resolution below cannot run ahead of that refusal.
    const provider = modelHasEncryptedAttributes(model)
      ? this.requireEncryption(model)
      : undefined;

    await this.resolveWriteLifecycle(model, item);

    const now = this.now();
    const putItem = provider
      ? await marshalPutItemEncrypted(model, item, provider, { now })
      : marshalPutItem(model, item, { now });

    const requireIfNotExists =
      opts.ifNotExists || requiresCreateNotExistsCondition(model);
    const cmd = new PutItemCommand({
      TableName: model.tableName,
      Item: putItem,
      ...(requireIfNotExists
        ? {
            ConditionExpression: 'attribute_not_exists(#pk)',
            ExpressionAttributeNames: { '#pk': model.roles.pk },
          }
        : {}),
    });

    try {
      await this.ddb.send(cmd, this.sendOptions);
    } catch (err) {
      throw this.mapError(err);
    }

    // The write landed, so the caller's value holds the creation time it stored.
    applyLifecycleAttributes(model, item, putItem);
  }

  async save(modelName: string, item: Record<string, unknown>): Promise<void> {
    const model = this.requireModel(modelName);
    assertMutableWritePolicy(model, 'save');
    assertNoProtectedOverwrite(model, 'save');
    const provider = modelHasEncryptedAttributes(model)
      ? this.requireEncryption(model)
      : undefined;

    await this.resolveWriteLifecycle(model, item);

    const now = this.now();
    const putItem = provider
      ? await marshalPutItemEncrypted(model, item, provider, { now })
      : marshalPutItem(model, item, { now });

    const cmd = new PutItemCommand({
      TableName: model.tableName,
      Item: putItem,
    });

    try {
      await this.ddb.send(cmd, this.sendOptions);
    } catch (err) {
      throw this.mapError(err);
    }

    // Reusing this value must keep its creation time; see the helper.
    applyLifecycleAttributes(model, item, putItem);
  }

  /**
   * Resolve the creation time a managed write must store, from the item it
   * targets. See `resolveStoredCreatedAt` for the rule every put path shares.
   */
  private async resolveWriteLifecycle(
    model: Model,
    item: Record<string, unknown>,
  ): Promise<void> {
    // A write refuses a payload the model cannot represent before it issues any
    // request, so the resolution read never runs ahead of validation.
    assertKnownAttributes(model, item);
    try {
      await resolveStoredCreatedAt(this.ddb, model, item, this.sendOptions);
    } catch (err) {
      throw this.mapError(err);
    }
  }

  /**
   * Resolve the creation times a transaction's puts must store, together.
   *
   * A transaction can hold 100 puts, and each put that carries no creation time
   * keeps the one the item stores. Reading those one at a time spends an execute
   * deadline on round trips before the commit is even attempted, so this reads
   * them in batches that also carry the caller's send options — including the
   * abort signal an execute deadline arrives as.
   */
  private async resolveWriteLifecycleBatch(
    requests: ReadonlyArray<{ model: Model; item: Record<string, unknown> }>,
  ): Promise<void> {
    if (requests.length === 0) return;
    try {
      await resolveStoredCreatedAtBatch(this.ddb, requests, this.sendOptions);
    } catch (err) {
      throw this.mapError(err);
    }
  }

  async get(
    modelName: string,
    key: Record<string, unknown>,
  ): Promise<Record<string, unknown>> {
    const model = this.requireModel(modelName);
    const provider = modelHasEncryptedAttributes(model)
      ? this.requireEncryption(model)
      : undefined;
    const cmd = new GetItemCommand({
      TableName: model.tableName,
      Key: marshalKey(model, key),
      ConsistentRead: true,
    });

    try {
      const resp = await this.ddb.send(cmd, this.sendOptions);
      if (!resp.Item)
        throw new TheorydbError('ErrItemNotFound', 'Item not found');
      const item = provider
        ? await decryptItemAttributes(model, resp.Item, provider)
        : resp.Item;
      return unmarshalItem(model, item, this.unmarshalOptions);
    } catch (err) {
      throw this.mapError(err);
    }
  }

  async getOrNull(
    modelName: string,
    key: Record<string, unknown>,
  ): Promise<Record<string, unknown> | null> {
    try {
      return await this.get(modelName, key);
    } catch (err) {
      if (hasTheorydbErrorCode(err, 'ErrItemNotFound')) return null;
      throw err;
    }
  }

  async update(
    modelName: string,
    item: Record<string, unknown>,
    fields: string[],
    opts: WritePolicyOptions = {},
  ): Promise<void> {
    const model = this.requireModel(modelName);
    assertMutableWritePolicy(model, 'update');
    const provider = modelHasEncryptedAttributes(model)
      ? this.requireEncryption(model)
      : undefined;
    const key = marshalKey(model, item);
    const binding = recordBindingFromKey(model, key);

    const versionAttr = model.roles.version;
    if (!versionAttr)
      throw new TheorydbError(
        'ErrInvalidModel',
        `Model ${model.name} does not define a version field`,
      );
    const currentVersion = item[versionAttr];
    if (
      currentVersion === undefined ||
      currentVersion === null ||
      currentVersion === ''
    ) {
      throw new TheorydbError(
        'ErrInvalidModel',
        `Update requires current version in field: ${versionAttr}`,
      );
    }

    const now = this.now();
    const names: Record<string, string> = {
      '#ver': versionAttr,
    };
    const values: Record<string, AttributeValue> = {
      ':expected': { N: String(currentVersion) },
      ':inc': { N: '1' },
    };

    const setParts: string[] = [];
    const removeParts: string[] = [];

    if (model.roles.updatedAt) {
      names['#updatedAt'] = model.roles.updatedAt;
      values[':now'] = { S: now };
      setParts.push('#updatedAt = :now');
    }

    assertProtectedFieldsCanMutate(
      model,
      policyFieldsForUpdate(model, fields),
      opts.protectedAttributes ?? [],
    );

    for (const field of fields) {
      const fieldIndex = setParts.length + removeParts.length;
      if (field === model.roles.pk || field === model.roles.sk) {
        throw new TheorydbError(
          'ErrInvalidModel',
          `Cannot update primary key field: ${field}`,
        );
      }
      if (field === model.roles.createdAt) {
        throw new TheorydbError(
          'ErrInvalidModel',
          `Cannot update createdAt field: ${field}`,
        );
      }
      if (field === versionAttr) {
        throw new TheorydbError(
          'ErrInvalidModel',
          `Do not include version in update fields: ${field}`,
        );
      }

      const schema = model.attributes.get(field);
      if (!schema)
        throw new TheorydbError(
          'ErrInvalidModel',
          `Unknown field for model ${model.name}: ${field}`,
        );

      const value = item[field];
      if (value === undefined) {
        throw new TheorydbError(
          'ErrInvalidModel',
          `Missing update value for field: ${field}`,
        );
      }

      const placeholder = `#f${fieldIndex}`;
      names[placeholder] = field;

      if (schema.omit_empty && isEmptyAttribute(schema, value)) {
        removeParts.push(placeholder);
        continue;
      }

      const valueKey = `:v${fieldIndex}`;
      values[valueKey] =
        schema.encryption !== undefined
          ? await encryptAttributeValue(schema, value, provider!, {
              model: model.name,
              attribute: field,
              binding,
            })
          : marshalScalar(schema, value);
      setParts.push(`${placeholder} = ${valueKey}`);
    }

    const updateParts: string[] = [];
    if (setParts.length) updateParts.push(`SET ${setParts.join(', ')}`);
    if (removeParts.length)
      updateParts.push(`REMOVE ${removeParts.join(', ')}`);
    updateParts.push(`ADD #ver :inc`);

    const cmd = new UpdateItemCommand({
      TableName: model.tableName,
      Key: key,
      ConditionExpression: '#ver = :expected',
      UpdateExpression: updateParts.join(' '),
      ExpressionAttributeNames: names,
      ExpressionAttributeValues: values,
    });

    try {
      await this.ddb.send(cmd, this.sendOptions);
    } catch (err) {
      throw this.mapError(err, { versionConflict: true });
    }
  }

  /**
   * Atomically add `by` to `attribute` on the item identified by `key` and
   * return the value the write produced.
   *
   * The whole addition is one UpdateItem with ADD and ReturnValues UPDATED_NEW,
   * so there is no read-modify-write and concurrent increments cannot lose each
   * other. An absent attribute is a counter at zero, so the first increment of
   * a fresh item yields `by`; the item need not exist.
   */
  async increment(
    modelName: string,
    key: Record<string, unknown>,
    attribute: string,
    by = 1,
  ): Promise<number> {
    const model = this.requireModel(modelName);
    assertMutableWritePolicy(model, 'increment');
    try {
      return await incrementAttribute(
        this.ddb,
        this.sendOptions,
        model,
        key,
        attribute,
        by,
      );
    } catch (err) {
      throw this.mapError(err);
    }
  }

  /**
   * Move `attribute` to `value` only when that moves it forward, and report
   * whether this call moved it.
   *
   * The write is conditional on the attribute being absent or smaller, so a
   * concurrent writer that already moved it further makes this a no-op instead
   * of a regression. A no-op returns `advanced: false` with the value the
   * attribute holds; it is never an error.
   */
  async advance(
    modelName: string,
    key: Record<string, unknown>,
    attribute: string,
    value: number,
  ): Promise<AdvanceResult> {
    const model = this.requireModel(modelName);
    assertMutableWritePolicy(model, 'advance');
    try {
      return await advanceAttribute(
        this.ddb,
        this.sendOptions,
        model,
        key,
        attribute,
        value,
      );
    } catch (err) {
      throw this.mapError(err);
    }
  }

  async delete(modelName: string, key: Record<string, unknown>): Promise<void> {
    const model = this.requireModel(modelName);
    assertMutableWritePolicy(model, 'delete');
    if (modelHasEncryptedAttributes(model)) this.requireEncryption(model);
    const cmd = new DeleteItemCommand({
      TableName: model.tableName,
      Key: marshalKey(model, key),
    });

    try {
      await this.ddb.send(cmd, this.sendOptions);
    } catch (err) {
      throw this.mapError(err);
    }
  }

  async batchGet(
    modelName: string,
    keys: Array<Record<string, unknown>>,
    opts: RetryOptions & { consistentRead?: boolean } = {},
  ): Promise<BatchGetResult> {
    const model = this.requireModel(modelName);
    const provider = modelHasEncryptedAttributes(model)
      ? this.requireEncryption(model)
      : undefined;

    const maxAttempts = opts.maxAttempts ?? 5;
    const baseDelayMs = opts.baseDelayMs ?? 25;
    const consistentRead = opts.consistentRead ?? true;

    const allItems: Array<Record<string, unknown>> = [];
    const unprocessedKeys: Array<Record<string, AttributeValue>> = [];

    for (const keyChunk of chunk(keys, 100)) {
      let pending = keyChunk.map((k) => marshalKey(model, k));

      for (let attempt = 1; attempt <= maxAttempts; attempt++) {
        const resp = await this.ddb.send(
          new BatchGetItemCommand({
            RequestItems: {
              [model.tableName]: {
                Keys: pending,
                ConsistentRead: consistentRead,
              },
            },
          }),
          this.sendOptions,
        );

        const got = resp.Responses?.[model.tableName] ?? [];
        if (provider) {
          const decrypted = await Promise.all(
            got.map((it) => decryptItemAttributes(model, it, provider)),
          );
          allItems.push(
            ...decrypted.map((it) =>
              unmarshalItem(model, it, this.unmarshalOptions),
            ),
          );
        } else {
          allItems.push(
            ...got.map((it) => unmarshalItem(model, it, this.unmarshalOptions)),
          );
        }

        const next = resp.UnprocessedKeys?.[model.tableName]?.Keys ?? [];
        if (next.length === 0) {
          pending = [];
          break;
        }

        pending = next;
        if (attempt < maxAttempts) {
          await sleep(baseDelayMs * attempt);
        }
      }

      unprocessedKeys.push(...pending);
    }

    return { items: allItems, unprocessedKeys };
  }

  async batchWrite(
    modelName: string,
    req: {
      puts?: Array<Record<string, unknown>>;
      deletes?: Array<Record<string, unknown>>;
    },
    opts: RetryOptions = {},
  ): Promise<BatchWriteResult> {
    const model = this.requireModel(modelName);
    if ((req.puts?.length ?? 0) > 0) {
      assertMutableWritePolicy(model, 'batch put');
      assertNoProtectedOverwrite(model, 'batch put');
    }
    if ((req.deletes?.length ?? 0) > 0) {
      assertMutableWritePolicy(model, 'batch delete');
    }
    const provider = modelHasEncryptedAttributes(model)
      ? this.requireEncryption(model)
      : undefined;

    const maxAttempts = opts.maxAttempts ?? 5;
    const baseDelayMs = opts.baseDelayMs ?? 25;

    const now = this.now();
    const writeRequests: WriteRequest[] = [];
    // The caller's value behind each put request, so the creation time this
    // batch stored can be written back once the request is durable.
    const putValues = new Map<
      WriteRequest,
      {
        item: Record<string, unknown>;
        marshaled: Record<string, AttributeValue>;
      }
    >();

    for (const item of req.puts ?? []) {
      // A batch put is a put: it resolves the item's creation time exactly as a
      // single put does, before the request is built.
      await this.resolveWriteLifecycle(model, item);
      const marshaledItem = provider
        ? await marshalPutItemEncrypted(model, item, provider, { now })
        : marshalPutItem(model, item, { now });
      const request: WriteRequest = {
        PutRequest: {
          Item: marshaledItem,
        },
      };
      putValues.set(request, { item, marshaled: marshaledItem });
      writeRequests.push(request);
    }

    for (const key of req.deletes ?? []) {
      writeRequests.push({
        DeleteRequest: {
          Key: marshalKey(model, key),
        },
      });
    }

    const unprocessed: WriteRequest[] = [];

    for (const requestChunk of chunk(writeRequests, 25)) {
      let pending = requestChunk;

      for (let attempt = 1; attempt <= maxAttempts; attempt++) {
        const resp = await this.ddb.send(
          new BatchWriteItemCommand({
            RequestItems: {
              [model.tableName]: pending,
            },
          }),
          this.sendOptions,
        );

        const next = resp.UnprocessedItems?.[model.tableName] ?? [];
        if (next.length === 0) {
          // Everything in this chunk is durable: record what it stored.
          for (const accepted of pending) {
            const put = putValues.get(accepted);
            if (put) applyLifecycleAttributes(model, put.item, put.marshaled);
          }
          pending = [];
          break;
        }

        pending = next;
        if (attempt < maxAttempts) {
          await sleep(baseDelayMs * attempt);
        }
      }

      unprocessed.push(...pending);
    }

    return { unprocessed };
  }

  async transactGet(
    actions: TransactGetAction[],
  ): Promise<Array<Record<string, unknown> | undefined>> {
    if (actions.length === 0) {
      throw new TheorydbError(
        'ErrInvalidOperator',
        'TransactGetItems requires at least one item',
      );
    }
    if (actions.length > 100) {
      throw new TheorydbError(
        'ErrInvalidOperator',
        'DynamoDB TransactGetItems supports up to 100 items',
      );
    }

    const models = actions.map((action) => this.requireModel(action.model));
    const transactItems: TransactGetItem[] = actions.map((action, index) => {
      const model = models[index]!;
      const get: NonNullable<TransactGetItem['Get']> = {
        TableName: model.tableName,
        Key: marshalKey(model, action.key),
      };
      if (action.projection && action.projection.length > 0) {
        const projection = buildProjectionExpression(model, action.projection);
        get.ProjectionExpression = projection.expression;
        get.ExpressionAttributeNames = projection.names;
      }
      return { Get: get };
    });

    let resp;
    try {
      resp = await this.ddb.send(
        new TransactGetItemsCommand({ TransactItems: transactItems }),
        this.sendOptions,
      );
    } catch (err) {
      throw this.mapError(err);
    }

    const responses = resp.Responses ?? [];
    return Promise.all(
      actions.map(async (_, index) => {
        const item = responses[index]?.Item;
        if (!item || Object.keys(item).length === 0) return undefined;
        const model = models[index]!;
        const provider = modelHasEncryptedAttributes(model)
          ? this.requireEncryption(model)
          : undefined;
        const plain = provider
          ? await decryptItemAttributes(model, item, provider)
          : item;
        return unmarshalItem(model, plain, this.unmarshalOptions);
      }),
    );
  }

  async transactWrite(actions: TransactAction[]): Promise<void> {
    if (actions.length > 100) {
      throw new TheorydbError(
        'ErrInvalidOperator',
        'DynamoDB TransactWriteItems supports up to 100 actions',
      );
    }

    const transactItems: TransactWriteItem[] = [];
    // The caller's value behind each put action, so the creation time the
    // committed transaction stored can be written back.
    const putValues: Array<{
      model: Model;
      item: Record<string, unknown>;
      marshaled: Record<string, AttributeValue>;
    }> = [];

    // A put refuses a payload the model cannot represent before any request, so
    // every put is validated first; the creation times the items decide are then
    // read in one batch rather than one read per put.
    const pendingCreationTimes: Array<{
      model: Model;
      item: Record<string, unknown>;
    }> = [];
    for (const a of actions) {
      if (a.kind !== 'put') continue;
      const putModel = this.requireModel(a.model);
      assertKnownAttributes(putModel, a.item);
      pendingCreationTimes.push({ model: putModel, item: a.item });
    }
    await this.resolveWriteLifecycleBatch(pendingCreationTimes);

    for (const a of actions) {
      const model = this.requireModel(a.model);
      const provider = modelHasEncryptedAttributes(model)
        ? this.requireEncryption(model)
        : undefined;

      switch (a.kind) {
        case 'put': {
          // The creation times of this transaction's puts were resolved in one
          // batched read before the writes were built.
          const item = provider
            ? await marshalPutItemEncrypted(model, a.item, provider, {
                now: this.now(),
              })
            : marshalPutItem(model, a.item, { now: this.now() });
          putValues.push({ model, item: a.item, marshaled: item });
          const put: Put = {
            TableName: model.tableName,
            Item: item,
          };
          if (a.ifNotExists || requiresCreateNotExistsCondition(model)) {
            put.ConditionExpression = 'attribute_not_exists(#pk)';
            put.ExpressionAttributeNames = { '#pk': model.roles.pk };
          }
          transactItems.push({ Put: put });
          break;
        }
        case 'update': {
          assertMutableWritePolicy(model, 'transaction update');
          let update: Update;
          if (isTransactModelUpdate(a)) {
            update = await buildTransactModelUpdate(
              this.ddb,
              model,
              a,
              provider,
              this.sendOptions,
              this.now(),
            );
          } else if (typeof a.updateFn === 'function') {
            const key = marshalKey(model, a.key);
            const builder = new UpdateBuilder(
              this.ddb,
              model,
              a.key,
              provider,
              this.sendOptions,
            );
            await a.updateFn(builder);
            const built = await builder.build();
            update = {
              TableName: model.tableName,
              Key: key,
              UpdateExpression: built.updateExpression,
              ConditionExpression: built.conditionExpression,
              ExpressionAttributeNames: built.expressionAttributeNames,
              ExpressionAttributeValues: built.expressionAttributeValues,
            };
          } else {
            const updateExpression = a.updateExpression;
            if (!updateExpression) {
              throw new TheorydbError(
                'ErrInvalidOperator',
                'Transaction update requires an updateExpression',
              );
            }
            assertRawUpdateExpressionAllowed(
              model,
              updateExpression,
              a.expressionAttributeNames,
            );
            if (provider) {
              throw new TheorydbError(
                'ErrInvalidModel',
                `Encrypted transaction updates for model ${model.name} must use updateFn or the model-based item + fields action`,
              );
            }
            update = {
              TableName: model.tableName,
              Key: marshalKey(model, a.key),
              UpdateExpression: updateExpression,
              ConditionExpression: a.conditionExpression,
              ExpressionAttributeNames: a.expressionAttributeNames,
              ExpressionAttributeValues: a.expressionAttributeValues,
            };
          }

          transactItems.push({ Update: update });
          break;
        }
        case 'delete':
          assertMutableWritePolicy(model, 'transaction delete');
          transactItems.push({
            Delete: {
              TableName: model.tableName,
              Key: marshalKey(model, a.key),
              ConditionExpression: a.conditionExpression,
              ExpressionAttributeNames: a.expressionAttributeNames,
              ExpressionAttributeValues: a.expressionAttributeValues,
            } satisfies Delete,
          });
          break;
        case 'condition':
          transactItems.push({
            ConditionCheck: {
              TableName: model.tableName,
              Key: marshalKey(model, a.key),
              ConditionExpression: a.conditionExpression,
              ExpressionAttributeNames: a.expressionAttributeNames,
              ExpressionAttributeValues: a.expressionAttributeValues,
            } satisfies ConditionCheck,
          });
          break;
        default:
          throw new TheorydbError(
            'ErrInvalidOperator',
            'Unknown transaction action',
          );
      }
    }

    try {
      await this.ddb.send(
        new TransactWriteItemsCommand({ TransactItems: transactItems }),
        this.sendOptions,
      );
    } catch (err) {
      throw this.mapError(err);
    }

    // The transaction committed, so each put value holds what it stored.
    for (const put of putValues) {
      applyLifecycleAttributes(put.model, put.item, put.marshaled);
    }
  }

  query(modelName: string): QueryBuilder {
    const model = this.requireModel(modelName);
    return new QueryBuilder(
      this.ddb,
      model,
      this.encryption,
      this.sendOptions,
      this.unmarshalOptions,
    );
  }

  scan(modelName: string): ScanBuilder {
    const model = this.requireModel(modelName);
    return new ScanBuilder(
      this.ddb,
      model,
      this.encryption,
      this.sendOptions,
      this.unmarshalOptions,
    );
  }

  updateBuilder(
    modelName: string,
    key: Record<string, unknown>,
  ): UpdateBuilder {
    const model = this.requireModel(modelName);
    return new UpdateBuilder(
      this.ddb,
      model,
      key,
      this.encryption,
      this.sendOptions,
      this.unmarshalOptions,
    );
  }
}

async function buildTransactModelUpdate(
  ddb: DynamoDBClient,
  model: Model,
  action: TransactModelUpdate,
  provider: EncryptionProvider | undefined,
  sendOptions: SendOptions | undefined,
  now: string,
): Promise<Update> {
  const builder = new UpdateBuilder(
    ddb,
    model,
    action.item,
    provider,
    sendOptions,
  );

  if (model.roles.updatedAt) {
    builder.set(model.roles.updatedAt, now);
  }

  for (const field of action.fields) {
    if (field === model.roles.createdAt || field === model.roles.updatedAt) {
      throw new TheorydbError(
        'ErrInvalidModel',
        `Cannot update lifecycle timestamp field: ${field}`,
      );
    }
    if (field === model.roles.version) {
      throw new TheorydbError(
        'ErrInvalidModel',
        `Do not include version in update fields: ${field}`,
      );
    }
    const schema = model.attributes.get(field);
    if (!schema) {
      throw new TheorydbError(
        'ErrInvalidModel',
        `Unknown field for model ${model.name}: ${field}`,
      );
    }

    const value = action.item[field];
    if (value === undefined) {
      throw new TheorydbError(
        'ErrInvalidModel',
        `Missing update value for field: ${field}`,
      );
    }

    if (schema.omit_empty && isEmptyAttribute(schema, value)) {
      builder.remove(field);
    } else {
      builder.set(field, value);
    }
  }

  const versionAttr = model.roles.version;
  if (action.expectedVersion !== undefined) {
    if (!versionAttr) {
      throw new TheorydbError(
        'ErrInvalidModel',
        `Model ${model.name} does not define a version field`,
      );
    }
    if (!Number.isInteger(action.expectedVersion)) {
      throw new TheorydbError(
        'ErrInvalidModel',
        'expectedVersion must be an integer',
      );
    }
    builder.add(versionAttr, 1);
    builder.conditionVersion(action.expectedVersion);
  }

  const built = await builder.build();
  const composed = composeConditions(
    built,
    action.conditionExpression,
    action.expressionAttributeNames,
    action.expressionAttributeValues,
  );

  return {
    TableName: model.tableName,
    Key: marshalKey(model, action.item),
    UpdateExpression: built.updateExpression,
    ConditionExpression: composed.conditionExpression,
    ...(Object.keys(composed.names).length
      ? { ExpressionAttributeNames: composed.names }
      : {}),
    ...(Object.keys(composed.values).length
      ? { ExpressionAttributeValues: composed.values }
      : {}),
  };
}

/**
 * Composes the generated version condition with a caller-supplied condition.
 * Caller placeholders that collide with generated ones are renamed and their
 * tokens rewritten, so the two conditions can always be joined with AND.
 */
function composeConditions(
  generated: {
    conditionExpression?: string;
    expressionAttributeNames?: Record<string, string>;
    expressionAttributeValues?: Record<string, AttributeValue>;
  },
  suppliedExpression: string | undefined,
  suppliedNames: Record<string, string> | undefined,
  suppliedValues: Record<string, AttributeValue> | undefined,
): {
  conditionExpression?: string;
  names: Record<string, string>;
  values: Record<string, AttributeValue>;
} {
  const names = { ...(generated.expressionAttributeNames ?? {}) };
  const values = { ...(generated.expressionAttributeValues ?? {}) };
  if (!suppliedExpression) {
    return {
      ...(generated.conditionExpression
        ? { conditionExpression: generated.conditionExpression }
        : {}),
      names,
      values,
    };
  }

  const callerNames = suppliedNames ?? {};
  const callerValues = suppliedValues ?? {};

  // Reserve every caller placeholder before rewriting anything. A name this pass
  // allocates is therefore never a name a later rule still has to move, which is
  // what made the previous loop cascade: renaming `#a` to `#caller1` could turn
  // a caller-supplied `#caller1` into a second collision and pull the predicate
  // that used it onto a different attribute.
  const takenNames = new Set([
    ...Object.keys(names),
    ...Object.keys(callerNames),
  ]);
  const takenValues = new Set([
    ...Object.keys(values),
    ...Object.keys(callerValues),
  ]);

  const renames = new Map<string, string>();
  for (const placeholder of Object.keys(callerNames)) {
    if (placeholder in names) {
      const target = nextFreePlaceholder('#caller', takenNames);
      takenNames.add(target);
      renames.set(placeholder, target);
    }
    names[renames.get(placeholder) ?? placeholder] = callerNames[placeholder]!;
  }
  for (const [placeholder, value] of Object.entries(callerValues)) {
    if (placeholder in values) {
      const target = nextFreePlaceholder(':caller', takenValues);
      takenValues.add(target);
      renames.set(placeholder, target);
    }
    values[renames.get(placeholder) ?? placeholder] = value;
  }

  // One pass over the caller expression, so a replacement is never rescanned by
  // another rule and no two caller predicates can collapse onto one placeholder.
  const expression =
    renames.size === 0
      ? (suppliedExpression as string)
      : rewritePlaceholders(suppliedExpression as string, renames);

  if (!generated.conditionExpression) {
    return { conditionExpression: expression, names, values };
  }
  return {
    conditionExpression: `(${generated.conditionExpression}) AND (${expression})`,
    names,
    values,
  };
}

function rewritePlaceholders(
  expression: string,
  renames: ReadonlyMap<string, string>,
): string {
  return expression.replace(
    /[#:][A-Za-z0-9_]+/g,
    (token) => renames.get(token) ?? token,
  );
}

function nextFreePlaceholder(
  prefix: string,
  used: ReadonlySet<string>,
): string {
  let index = 1;
  while (used.has(`${prefix}${index}`)) index += 1;
  return `${prefix}${index}`;
}

function isTransactModelUpdate(
  action: Extract<TransactAction, { kind: 'update' }>,
): action is TransactModelUpdate {
  return 'item' in action && Array.isArray(action.fields);
}

function policyFieldsForUpdate(
  model: Model,
  fields: readonly string[],
): string[] {
  const out = [...fields];
  if (model.roles.updatedAt) out.push(model.roles.updatedAt);
  if (model.roles.version) out.push(model.roles.version);
  return out;
}

function buildProjectionExpression(
  model: Model,
  fields: readonly string[],
): { expression: string; names: Record<string, string> } {
  const names: Record<string, string> = {};
  const parts: string[] = [];
  fields.forEach((field, index) => {
    const attr = model.attributes.get(field)?.attribute ?? field;
    const placeholder = `#p${index}`;
    names[placeholder] = attr;
    parts.push(placeholder);
  });
  return { expression: parts.join(', '), names };
}

function hasProtectedAttributes(model: Model): boolean {
  return model.writePolicy.protectedAttributes.length > 0;
}

function requiresCreateNotExistsCondition(model: Model): boolean {
  return isWriteOnceModel(model) || hasProtectedAttributes(model);
}

function assertNoProtectedOverwrite(model: Model, operation: string): void {
  if (!hasProtectedAttributes(model)) return;
  throw new TheorydbError('ErrProtectedFieldMutation', operation);
}
