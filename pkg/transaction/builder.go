package transaction

import (
	"context"
	"errors"
	"fmt"
	"io"
	"reflect"
	"strings"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/google/uuid"

	"github.com/theory-cloud/tabletheory/v7/internal/encryption"
	"github.com/theory-cloud/tabletheory/v7/internal/expr"
	"github.com/theory-cloud/tabletheory/v7/internal/fieldcodec"
	"github.com/theory-cloud/tabletheory/v7/internal/reflectutil"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	customerrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
	"github.com/theory-cloud/tabletheory/v7/pkg/model"
	"github.com/theory-cloud/tabletheory/v7/pkg/query"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	pkgTypes "github.com/theory-cloud/tabletheory/v7/pkg/types"
)

const (
	maxTransactOperations = 100
)

var retrySchedule = []time.Duration{
	100 * time.Millisecond,
	200 * time.Millisecond,
	400 * time.Millisecond,
	800 * time.Millisecond,
}

type dynamoTransactAPI interface {
	TransactWriteItems(ctx context.Context, params *dynamodb.TransactWriteItemsInput, optFns ...func(*dynamodb.Options)) (*dynamodb.TransactWriteItemsOutput, error)
}

// Builder implements the core.TransactionBuilder interface.
type Builder struct {
	client     dynamoTransactAPI
	ctx        context.Context
	err        error
	session    *session.Session
	registry   *model.Registry
	converter  *pkgTypes.Converter
	operations []transactOperation
	// storedPuts pairs each put operation's model value with the item the
	// transaction wrote, so a committed transaction can report the lifecycle
	// values it stored back into the value that produced them.
	storedPuts []storedPut
}

// storedPut is one put operation's model value beside the item it wrote.
type storedPut struct {
	model    any
	metadata *model.Metadata
	item     map[string]types.AttributeValue
}

type operationType int

const (
	opPut operationType = iota
	opCreate
	opUpdate
	opUpdateWithBuilder
	opDelete
	opConditionCheck
)

type transactOperation struct {
	model      any
	metadata   *model.Metadata
	updateFn   func(core.UpdateBuilder) error
	fields     []string
	conditions []core.TransactCondition
	typ        operationType
}

type rawCondition struct {
	values     map[string]types.AttributeValue
	expression string
}

// NewBuilder creates a new transaction builder backed by the provided session, registry, and converter.
func NewBuilder(sess *session.Session, registry *model.Registry, converter *pkgTypes.Converter) *Builder {
	return &Builder{
		session:   sess,
		registry:  registry,
		converter: converter,
		ctx:       context.Background(),
	}
}

// Put schedules a put (upsert) operation.
func (b *Builder) Put(model any, conditions ...core.TransactCondition) core.TransactionBuilder {
	b.addOperation(opPut, model, nil, nil, conditions)
	return b
}

// Create schedules a conditional put guarded by attribute_not_exists on the primary key.
func (b *Builder) Create(model any, conditions ...core.TransactCondition) core.TransactionBuilder {
	cond := append([]core.TransactCondition{
		{Kind: core.TransactConditionKindPrimaryKeyNotExists},
	}, conditions...)
	b.addOperation(opCreate, model, nil, nil, cond)
	return b
}

// Update schedules a partial update using the provided fields.
func (b *Builder) Update(model any, fields []string, conditions ...core.TransactCondition) core.TransactionBuilder {
	if len(fields) == 0 {
		b.recordError(errors.New("transaction update requires at least one field"))
		return b
	}
	fieldCopy := append([]string(nil), fields...)
	b.addOperation(opUpdate, model, fieldCopy, nil, conditions)
	return b
}

// UpdateWithBuilder schedules a complex update using the UpdateBuilder DSL.
func (b *Builder) UpdateWithBuilder(model any, updateFn func(core.UpdateBuilder) error, conditions ...core.TransactCondition) core.TransactionBuilder {
	if updateFn == nil {
		b.recordError(errors.New("update builder function cannot be nil"))
		return b
	}
	b.addOperation(opUpdateWithBuilder, model, nil, updateFn, conditions)
	return b
}

// Delete schedules a delete operation.
func (b *Builder) Delete(model any, conditions ...core.TransactCondition) core.TransactionBuilder {
	b.addOperation(opDelete, model, nil, nil, conditions)
	return b
}

// ConditionCheck schedules a condition check.
func (b *Builder) ConditionCheck(model any, conditions ...core.TransactCondition) core.TransactionBuilder {
	if len(conditions) == 0 {
		b.recordError(errors.New("condition check requires at least one condition"))
		return b
	}
	b.addOperation(opConditionCheck, model, nil, nil, conditions)
	return b
}

// WithContext sets the execution context for the transaction.
func (b *Builder) WithContext(ctx context.Context) core.TransactionBuilder {
	if ctx == nil {
		b.ctx = context.Background()
	} else {
		b.ctx = ctx
	}
	return b
}

// Execute commits the transaction using the builder's configured context.
func (b *Builder) Execute() error {
	return b.ExecuteWithContext(b.ctx)
}

// ExecuteWithContext commits the transaction with an explicit context override.
func (b *Builder) ExecuteWithContext(ctx context.Context) error {
	if ctx == nil {
		ctx = context.Background()
	}

	if b.err != nil {
		return b.err
	}
	if len(b.operations) == 0 {
		return errors.New("transaction has no operations")
	}

	items, err := b.materializeOperationsWithContext(ctx)
	if err != nil {
		return err
	}

	input := &dynamodb.TransactWriteItemsInput{
		TransactItems:      items,
		ClientRequestToken: aws.String(uuid.NewString()),
	}

	if err := b.executeWithRetry(ctx, input); err != nil {
		return err
	}

	// The transaction committed, so each put value holds the lifecycle values
	// its own write stored.
	for _, put := range b.storedPuts {
		recordStoredTimestamps(put.model, put.metadata, put.item)
	}

	// Allow builder reuse after successful execution
	b.operations = nil
	b.storedPuts = nil
	return nil
}

func (b *Builder) addOperation(opType operationType, model any, fields []string, updateFn func(core.UpdateBuilder) error, conditions []core.TransactCondition) {
	if b.err != nil {
		return
	}
	if model == nil {
		b.recordError(errors.New("model cannot be nil"))
		return
	}
	if len(b.operations) >= maxTransactOperations {
		b.recordError(fmt.Errorf("%w: dynamodb transactions support up to %d operations", customerrors.ErrInvalidOperator, maxTransactOperations))
		return
	}

	if err := b.registry.Register(model); err != nil {
		b.recordError(err)
		return
	}

	metadata, err := b.registry.GetMetadata(model)
	if err != nil {
		b.recordError(err)
		return
	}
	if err := validateWritePolicyForOperation(opType, metadata, fields); err != nil {
		b.recordError(err)
		return
	}

	b.operations = append(b.operations, transactOperation{
		typ:        opType,
		model:      model,
		metadata:   metadata,
		fields:     fields,
		updateFn:   updateFn,
		conditions: cloneTransactConditions(conditions),
	})
}

func validateWritePolicyForOperation(opType operationType, metadata *model.Metadata, fields []string) error {
	switch opType {
	case opCreate, opConditionCheck:
		return nil
	case opPut:
		if err := rejectWriteOnceMutation(metadata, "transaction put"); err != nil {
			return err
		}
		return rejectProtectedOverwrite(metadata, "transaction put")
	case opUpdate:
		if err := rejectWriteOnceMutation(metadata, "transaction update"); err != nil {
			return err
		}
		return rejectProtectedFieldMutation(metadata, fields)
	case opUpdateWithBuilder:
		return rejectWriteOnceMutation(metadata, "transaction update builder")
	case opDelete:
		return rejectWriteOnceMutation(metadata, "transaction delete")
	default:
		return nil
	}
}

func (b *Builder) recordError(err error) {
	if err != nil && b.err == nil {
		b.err = err
	}
}

func (b *Builder) materializeOperations() ([]types.TransactWriteItem, error) {
	return b.materializeOperationsWithContext(b.ctx)
}

// materializeOperationsWithContext turns the composed operations into the writes
// one execution sends, using the context that execution was given.
//
// It runs in three passes because the creation-time reads are a batch, not a read
// per put: the first pass marshals every put and collects the writes whose
// creation time the item decides, the second reads all of those in one batched
// request that honors ctx, and the third builds the writes. Composing a
// transaction still never touches the network; this is the execution.
func (b *Builder) materializeOperationsWithContext(ctx context.Context) ([]types.TransactWriteItem, error) {
	if ctx == nil {
		ctx = context.Background()
	}

	items := make([]types.TransactWriteItem, 0, len(b.operations))
	b.storedPuts = make([]storedPut, 0, len(b.operations))

	putItems := make(map[int]map[string]types.AttributeValue, len(b.operations))
	pending := make([]pendingCreationTime, 0, len(b.operations))

	for idx, op := range b.operations {
		if op.typ != opPut && op.typ != opCreate {
			continue
		}
		item, err := b.marshalPutOperation(op)
		if err != nil {
			return nil, err
		}
		putItems[idx] = item
		if entry, ok := pendingCreationTimeFor(op.model, op.metadata, item); ok {
			pending = append(pending, entry)
		}
	}

	// A builder with no session has no client to read with, so it resolves
	// nothing: the write is still built, which is how a transaction assembled
	// against an already-injected client behaves. Every session-backed builder
	// reads, and a session that cannot produce a client fails the write instead
	// of guessing a creation time.
	if len(pending) > 0 && b.session != nil {
		client, err := b.creationTimeReader()
		if err != nil {
			return nil, err
		}
		if err := resolveCreationTimes(ctx, client, pending); err != nil {
			return nil, err
		}
	}

	for idx, op := range b.operations {
		item, err := b.buildWriteItem(idx, op, putItems)
		if err != nil {
			return nil, err
		}
		if item.Put != nil {
			b.storedPuts = append(b.storedPuts, storedPut{
				model:    op.model,
				metadata: op.metadata,
				item:     item.Put.Item,
			})
		}
		items = append(items, item)
	}

	return items, nil
}

// creationTimeReader is the client the creation-time reads use. A session that
// cannot produce one fails the transaction before any write is attempted.
func (b *Builder) creationTimeReader() (session.DynamoDBAPI, error) {
	if b.session == nil {
		return nil, errors.New("dynamodb session is not configured")
	}
	client, err := b.session.API()
	if err != nil {
		return nil, fmt.Errorf("failed to get client to resolve the stored creation time: %w", err)
	}
	return client, nil
}

func (b *Builder) buildWriteItem(
	index int,
	op transactOperation,
	putItems map[int]map[string]types.AttributeValue,
) (types.TransactWriteItem, error) {
	switch op.typ {
	case opPut, opCreate:
		put, err := b.buildPut(op, putItems[index])
		if err != nil {
			return types.TransactWriteItem{}, err
		}
		return types.TransactWriteItem{Put: put}, nil
	case opUpdate:
		update, err := b.buildFieldUpdate(op)
		if err != nil {
			return types.TransactWriteItem{}, err
		}
		return types.TransactWriteItem{Update: update}, nil
	case opUpdateWithBuilder:
		update, err := b.buildBuilderUpdate(op, index)
		if err != nil {
			return types.TransactWriteItem{}, err
		}
		return types.TransactWriteItem{Update: update}, nil
	case opDelete:
		del, err := b.buildDelete(op)
		if err != nil {
			return types.TransactWriteItem{}, err
		}
		return types.TransactWriteItem{Delete: del}, nil
	case opConditionCheck:
		check, err := b.buildConditionCheck(op)
		if err != nil {
			return types.TransactWriteItem{}, err
		}
		return types.TransactWriteItem{ConditionCheck: check}, nil
	default:
		return types.TransactWriteItem{}, fmt.Errorf("unsupported transaction operation: %d", op.typ)
	}
}

// marshalPutOperation marshals one put's item, with the managed lifecycle
// timestamps a put owns. It sends nothing: the creation time a write keeps is
// resolved for the whole transaction in one batched read.
func (b *Builder) marshalPutOperation(op transactOperation) (map[string]types.AttributeValue, error) {
	tx := &Transaction{
		session:   b.session,
		registry:  b.registry,
		converter: b.converter,
	}

	item, err := tx.marshalItem(op.model, op.metadata)
	if err != nil {
		return nil, fmt.Errorf("failed to marshal item for put: %w", err)
	}
	return item, nil
}

// buildPut assembles one put from the item marshaled for it and the conditions
// the caller added.
func (b *Builder) buildPut(op transactOperation, item map[string]types.AttributeValue) (*types.Put, error) {
	builder := expr.NewBuilderWithConverter(b.converter)

	rawConds, err := b.applyConditionsToBuilder(op.metadata, builder, op.conditions)
	if err != nil {
		return nil, err
	}

	components := builder.Build()
	exprStr, names, values, err := b.mergeRawConditions(components.ConditionExpression, components.ExpressionAttributeNames, components.ExpressionAttributeValues, rawConds)
	if err != nil {
		return nil, err
	}

	put := &types.Put{
		TableName: aws.String(op.metadata.TableName),
		Item:      item,
	}

	if exprStr != "" {
		put.ConditionExpression = aws.String(exprStr)
	}
	if len(names) > 0 {
		put.ExpressionAttributeNames = names
	}
	if len(values) > 0 {
		put.ExpressionAttributeValues = values
	}

	return put, nil
}

func (b *Builder) buildFieldUpdate(op transactOperation) (*types.Update, error) {
	tx := &Transaction{
		session:   b.session,
		registry:  b.registry,
		converter: b.converter,
	}

	key, err := tx.extractPrimaryKey(op.model, op.metadata)
	if err != nil {
		return nil, fmt.Errorf("failed to extract primary key: %w", err)
	}

	value := reflect.ValueOf(op.model)
	if value.Kind() == reflect.Pointer {
		value = value.Elem()
	}

	builder := expr.NewBuilderWithConverter(b.converter)
	for _, field := range op.fields {
		fieldMeta := op.metadata.Fields[field]
		if fieldMeta == nil {
			return nil, fmt.Errorf("unknown field %s for update", field)
		}
		switch {
		case fieldMeta.IsCreatedAt, fieldMeta.IsUpdatedAt:
			return nil, fmt.Errorf("%w: cannot update lifecycle timestamp field %s", customerrors.ErrInvalidModel, field)
		case fieldMeta.IsVersion:
			return nil, fmt.Errorf("%w: do not include version in update fields: %s", customerrors.ErrInvalidModel, field)
		}
		fieldValue, err := fieldByIndexPath(value, fieldMeta.IndexPath)
		if err != nil {
			return nil, fmt.Errorf("failed to read field %s: %w", field, err)
		}
		if fieldMeta.OmitEmpty && reflectutil.IsEmpty(fieldValue) {
			if err := builder.AddUpdateRemove(fieldMeta.DBName); err != nil {
				return nil, fmt.Errorf("failed to build removal for %s: %w", field, err)
			}
			continue
		}
		valueToSet := fieldValue.Interface()
		if fieldcodec.HasJSONTag(fieldMeta.Tags) {
			normalized, err := fieldcodec.NormalizeJSONReflectValue(fieldMeta.Type, fieldValue)
			if err != nil {
				return nil, fmt.Errorf("failed to normalize json field %s: %w", field, err)
			}
			valueToSet = normalized
		}
		if err := builder.AddUpdateSet(fieldMeta.DBName, valueToSet); err != nil {
			return nil, fmt.Errorf("failed to build update for %s: %w", field, err)
		}
	}

	if op.metadata.UpdatedAtField != nil {
		if err := builder.AddUpdateSet(op.metadata.UpdatedAtField.DBName, tx.writeClock()); err != nil {
			return nil, fmt.Errorf("failed to build updated_at update: %w", err)
		}
	}

	rawConds, err := b.applyConditionsToBuilder(op.metadata, builder, op.conditions)
	if err != nil {
		return nil, err
	}

	components := builder.Build()
	if components.UpdateExpression == "" {
		return nil, errors.New("update expression cannot be empty")
	}

	conditionExpr, names, values, err := b.mergeRawConditions(components.ConditionExpression, components.ExpressionAttributeNames, components.ExpressionAttributeValues, rawConds)
	if err != nil {
		return nil, err
	}

	if encryption.MetadataHasEncryptedFields(op.metadata) {
		if err := encryption.FailClosedIfEncryptedWithoutKMSKeyARN(b.session, op.metadata); err != nil {
			return nil, err
		}
		cfg := b.session.Config()
		keyARN := ""
		var rng io.Reader
		if cfg != nil {
			keyARN = cfg.KMSKeyARN
			rng = cfg.EncryptionRand
		}
		var svc *encryption.Service
		if cfg != nil && cfg.KMSClient != nil {
			svc = encryption.NewServiceWithRand(keyARN, cfg.KMSClient, rng)
		} else {
			svc = encryption.NewServiceFromAWSConfigWithRand(keyARN, b.session.AWSConfig(), rng)
		}
		ctx := b.ctx
		if ctx == nil {
			ctx = context.Background()
		}
		binding, err := encryption.NewRecordBindingFromKey(op.metadata.TableName, op.metadata, key)
		if err != nil {
			return nil, fmt.Errorf("cannot bind encrypted update values to the record key: %w", err)
		}
		if err := encryption.EncryptUpdateExpressionValues(ctx, svc, binding, op.metadata, components.UpdateExpression, names, values); err != nil {
			return nil, err
		}
	}

	update := &types.Update{
		TableName:        aws.String(op.metadata.TableName),
		Key:              key,
		UpdateExpression: aws.String(components.UpdateExpression),
	}

	if conditionExpr != "" {
		update.ConditionExpression = aws.String(conditionExpr)
	}
	if len(names) > 0 {
		update.ExpressionAttributeNames = names
	}
	if len(values) > 0 {
		update.ExpressionAttributeValues = values
	}

	return update, nil
}

func (b *Builder) buildBuilderUpdate(op transactOperation, index int) (*types.Update, error) {
	capture := &capturingUpdateExecutor{}
	q := query.New(op.model, adaptMetadata(op.metadata), capture)

	if err := b.populateKeyConditions(q, op.metadata, op.model); err != nil {
		return nil, err
	}

	builderConds, rawConds, err := b.partitionBuilderConditions(op.metadata, op.conditions)
	if err != nil {
		return nil, err
	}

	ubInterface := query.NewUpdateBuilder(q)
	ubImpl, ok := ubInterface.(*query.UpdateBuilder)
	if !ok {
		return nil, fmt.Errorf("unsupported update builder type %T", ubInterface)
	}

	if err := b.applyConditionsToUpdateBuilder(ubImpl, op.metadata, builderConds); err != nil {
		return nil, err
	}

	if err := op.updateFn(ubImpl); err != nil {
		return nil, err
	}

	if !capture.executed {
		if err := ubImpl.Execute(); err != nil {
			return nil, err
		}
	}

	if capture.compiled == nil {
		return nil, fmt.Errorf("update builder for operation %d did not produce an expression", index)
	}

	update := &types.Update{
		TableName: aws.String(op.metadata.TableName),
		Key:       capture.key,
	}

	if capture.compiled.UpdateExpression == "" {
		return nil, errors.New("update builder produced empty update expression")
	}
	update.UpdateExpression = aws.String(capture.compiled.UpdateExpression)

	if capture.compiled.ConditionExpression != "" {
		update.ConditionExpression = aws.String(capture.compiled.ConditionExpression)
	}

	if len(capture.compiled.ExpressionAttributeNames) > 0 {
		update.ExpressionAttributeNames = capture.compiled.ExpressionAttributeNames
	}

	if len(capture.compiled.ExpressionAttributeValues) > 0 {
		update.ExpressionAttributeValues = capture.compiled.ExpressionAttributeValues
	}

	if len(rawConds) > 0 {
		conditionExpr := ""
		if update.ConditionExpression != nil {
			conditionExpr = aws.ToString(update.ConditionExpression)
		}

		names := update.ExpressionAttributeNames
		values := update.ExpressionAttributeValues

		mergedExpr, mergedNames, mergedValues, err := b.mergeRawConditions(conditionExpr, names, values, rawConds)
		if err != nil {
			return nil, err
		}

		if mergedExpr != "" {
			update.ConditionExpression = aws.String(mergedExpr)
		}
		if len(mergedNames) > 0 {
			update.ExpressionAttributeNames = mergedNames
		}
		if len(mergedValues) > 0 {
			update.ExpressionAttributeValues = mergedValues
		}
	}

	if encryption.MetadataHasEncryptedFields(op.metadata) && update.UpdateExpression != nil && len(update.ExpressionAttributeValues) > 0 {
		if err := encryption.FailClosedIfEncryptedWithoutKMSKeyARN(b.session, op.metadata); err != nil {
			return nil, err
		}
		cfg := b.session.Config()
		keyARN := ""
		var rng io.Reader
		if cfg != nil {
			keyARN = cfg.KMSKeyARN
			rng = cfg.EncryptionRand
		}
		var svc *encryption.Service
		if cfg != nil && cfg.KMSClient != nil {
			svc = encryption.NewServiceWithRand(keyARN, cfg.KMSClient, rng)
		} else {
			svc = encryption.NewServiceFromAWSConfigWithRand(keyARN, b.session.AWSConfig(), rng)
		}
		ctx := b.ctx
		if ctx == nil {
			ctx = context.Background()
		}
		binding, err := encryption.NewRecordBindingFromKey(op.metadata.TableName, op.metadata, capture.key)
		if err != nil {
			return nil, fmt.Errorf("cannot bind encrypted update values to the record key: %w", err)
		}
		if err := encryption.EncryptUpdateExpressionValues(ctx, svc, binding, op.metadata, aws.ToString(update.UpdateExpression), update.ExpressionAttributeNames, update.ExpressionAttributeValues); err != nil {
			return nil, err
		}
	}

	return update, nil
}

func (b *Builder) buildDelete(op transactOperation) (*types.Delete, error) {
	tx := &Transaction{
		session:   b.session,
		registry:  b.registry,
		converter: b.converter,
	}

	key, err := tx.extractPrimaryKey(op.model, op.metadata)
	if err != nil {
		return nil, fmt.Errorf("failed to extract primary key: %w", err)
	}

	builder := expr.NewBuilderWithConverter(b.converter)
	rawConds, err := b.applyConditionsToBuilder(op.metadata, builder, op.conditions)
	if err != nil {
		return nil, err
	}

	components := builder.Build()
	conditionExpr, names, values, err := b.mergeRawConditions(components.ConditionExpression, components.ExpressionAttributeNames, components.ExpressionAttributeValues, rawConds)
	if err != nil {
		return nil, err
	}

	deleteItem := &types.Delete{
		TableName: aws.String(op.metadata.TableName),
		Key:       key,
	}

	if conditionExpr != "" {
		deleteItem.ConditionExpression = aws.String(conditionExpr)
	}
	if len(names) > 0 {
		deleteItem.ExpressionAttributeNames = names
	}
	if len(values) > 0 {
		deleteItem.ExpressionAttributeValues = values
	}

	return deleteItem, nil
}

func (b *Builder) buildConditionCheck(op transactOperation) (*types.ConditionCheck, error) {
	tx := &Transaction{
		session:   b.session,
		registry:  b.registry,
		converter: b.converter,
	}

	key, err := tx.extractPrimaryKey(op.model, op.metadata)
	if err != nil {
		return nil, fmt.Errorf("failed to extract primary key: %w", err)
	}

	builder := expr.NewBuilderWithConverter(b.converter)
	rawConds, err := b.applyConditionsToBuilder(op.metadata, builder, op.conditions)
	if err != nil {
		return nil, err
	}

	components := builder.Build()
	if components.ConditionExpression == "" && len(rawConds) == 0 {
		return nil, errors.New("condition check requires at least one condition")
	}

	conditionExpr, names, values, err := b.mergeRawConditions(components.ConditionExpression, components.ExpressionAttributeNames, components.ExpressionAttributeValues, rawConds)
	if err != nil {
		return nil, err
	}

	check := &types.ConditionCheck{
		TableName: aws.String(op.metadata.TableName),
		Key:       key,
	}

	if conditionExpr != "" {
		check.ConditionExpression = aws.String(conditionExpr)
	}
	if len(names) > 0 {
		check.ExpressionAttributeNames = names
	}
	if len(values) > 0 {
		check.ExpressionAttributeValues = values
	}

	return check, nil
}

func (b *Builder) populateKeyConditions(q *query.Query, metadata *model.Metadata, model any) error {
	value := reflect.ValueOf(model)
	if value.Kind() == reflect.Pointer {
		value = value.Elem()
	}

	if metadata.PrimaryKey == nil || metadata.PrimaryKey.PartitionKey == nil {
		return errors.New("model is missing primary key metadata")
	}

	pkMeta := metadata.PrimaryKey.PartitionKey
	pkValue, err := fieldByIndexPath(value, pkMeta.IndexPath)
	if err != nil {
		return fmt.Errorf("failed to read partition key %s: %w", pkMeta.Name, err)
	}
	if pkValue.IsZero() {
		return fmt.Errorf("partition key %s is required", pkMeta.Name)
	}

	q.Where(pkMeta.Name, "=", pkValue.Interface())

	if metadata.PrimaryKey.SortKey != nil {
		skMeta := metadata.PrimaryKey.SortKey
		skValue, err := fieldByIndexPath(value, skMeta.IndexPath)
		if err != nil {
			return fmt.Errorf("failed to read sort key %s: %w", skMeta.Name, err)
		}
		if skValue.IsZero() {
			return fmt.Errorf("sort key %s is required", skMeta.Name)
		}
		q.Where(skMeta.Name, "=", skValue.Interface())
	}

	return nil
}

func (b *Builder) applyConditionsToBuilder(metadata *model.Metadata, builder *expr.Builder, conditions []core.TransactCondition) ([]rawCondition, error) {
	raw := make([]rawCondition, 0)
	for _, cond := range conditions {
		kind := cond.Kind
		if kind == "" {
			kind = core.TransactConditionKindField
		}

		switch kind {
		case core.TransactConditionKindField:
			attrName, err := b.resolveAttributeName(metadata, cond.Field)
			if err != nil {
				return nil, err
			}
			if cond.Operator == "" {
				return nil, fmt.Errorf("operator required for condition on %s", cond.Field)
			}
			if err := builder.AddConditionExpression(attrName, cond.Operator, cond.Value); err != nil {
				return nil, err
			}
		case core.TransactConditionKindPrimaryKeyExists:
			if err := b.addPrimaryKeyCondition(metadata, builder, "attribute_exists"); err != nil {
				return nil, err
			}
		case core.TransactConditionKindPrimaryKeyNotExists:
			if err := b.addPrimaryKeyCondition(metadata, builder, "attribute_not_exists"); err != nil {
				return nil, err
			}
		case core.TransactConditionKindVersionEquals:
			fieldName, err := b.versionAttributeName(metadata)
			if err != nil {
				return nil, err
			}
			if err := builder.AddConditionExpression(fieldName, "=", cond.Value); err != nil {
				return nil, err
			}
		case core.TransactConditionKindExpression:
			rc, err := b.buildRawCondition(cond)
			if err != nil {
				return nil, err
			}
			raw = append(raw, rc)
		default:
			return nil, fmt.Errorf("unsupported transaction condition type %s", cond.Kind)
		}
	}
	return raw, nil
}

func (b *Builder) resolveAttributeName(metadata *model.Metadata, field string) (string, error) {
	if metadata == nil {
		return field, nil
	}
	if field == "" {
		return "", errors.New("condition field cannot be empty")
	}

	if meta, ok := metadata.Fields[field]; ok && meta != nil && meta.DBName != "" {
		return meta.DBName, nil
	}
	if meta, ok := metadata.FieldsByDBName[field]; ok && meta != nil {
		return meta.DBName, nil
	}
	return field, nil
}

func (b *Builder) versionAttributeName(metadata *model.Metadata) (string, error) {
	if metadata.VersionField != nil && metadata.VersionField.DBName != "" {
		return metadata.VersionField.DBName, nil
	}
	if metadata.VersionField != nil {
		return metadata.VersionField.Name, nil
	}

	if meta, ok := metadata.Fields["Version"]; ok && meta.DBName != "" {
		return meta.DBName, nil
	}

	return "", errors.New("model does not define a version field")
}

func (b *Builder) addPrimaryKeyCondition(metadata *model.Metadata, builder *expr.Builder, operator string) error {
	if metadata.PrimaryKey == nil || metadata.PrimaryKey.PartitionKey == nil {
		return errors.New("model is missing primary key metadata")
	}

	if err := builder.AddConditionExpression(metadata.PrimaryKey.PartitionKey.DBName, operator, nil); err != nil {
		return err
	}

	if metadata.PrimaryKey.SortKey != nil {
		if err := builder.AddConditionExpression(metadata.PrimaryKey.SortKey.DBName, operator, nil); err != nil {
			return err
		}
	}
	return nil
}

func (b *Builder) buildRawCondition(cond core.TransactCondition) (rawCondition, error) {
	expression := strings.TrimSpace(cond.Expression)
	if expression == "" {
		return rawCondition{}, errors.New("condition expression cannot be empty")
	}

	values := make(map[string]types.AttributeValue, len(cond.Values))
	for key, val := range cond.Values {
		av, err := b.converter.ToAttributeValue(val)
		if err != nil {
			return rawCondition{}, fmt.Errorf("failed to convert condition value for %s: %w", key, err)
		}
		values[key] = av
	}

	return rawCondition{
		expression: expression,
		values:     values,
	}, nil
}

func (b *Builder) mergeRawConditions(expression string, names map[string]string, values map[string]types.AttributeValue, raw []rawCondition) (string, map[string]string, map[string]types.AttributeValue, error) {
	if names == nil {
		names = make(map[string]string)
	}
	if values == nil {
		values = make(map[string]types.AttributeValue)
	}

	resultExpr := expression
	for _, rc := range raw {
		if resultExpr == "" {
			resultExpr = rc.expression
		} else {
			resultExpr = fmt.Sprintf("(%s) AND (%s)", resultExpr, rc.expression)
		}

		for k, v := range rc.values {
			if _, exists := values[k]; exists {
				return "", nil, nil, fmt.Errorf("duplicate condition value placeholder: %s", k)
			}
			values[k] = v
		}
	}

	return resultExpr, names, values, nil
}

func (b *Builder) executeWithRetry(ctx context.Context, input *dynamodb.TransactWriteItemsInput) error {
	var attempt int

	for {
		if b.client == nil {
			if b.session == nil {
				return errors.New("dynamodb session is not configured")
			}
			client, err := b.session.API()
			if err != nil {
				return err
			}
			b.client = client
		}

		_, err := b.client.TransactWriteItems(ctx, input)
		if err == nil {
			return nil
		}

		retryable, translated := b.translateError(err)
		if !retryable || attempt >= len(retrySchedule) {
			return translated
		}

		sleep := retrySchedule[attempt]
		attempt++

		timer := time.NewTimer(sleep)
		select {
		case <-ctx.Done():
			timer.Stop()
			return ctx.Err()
		case <-timer.C:
			// retry
		}
	}
}

func (b *Builder) translateError(err error) (bool, error) {
	var canceled *types.TransactionCanceledException
	if errors.As(err, &canceled) {
		retryable := true
		for _, reason := range canceled.CancellationReasons {
			if reason.Code == nil || *reason.Code == cancellationNoneCode {
				continue
			}
			if !isRetryableReason(*reason.Code) {
				retryable = false
				break
			}
		}
		return retryable, b.buildTransactionError(canceled, err)
	}

	return false, err
}

func (b *Builder) buildTransactionError(exc *types.TransactionCanceledException, original error) error {
	// Preserve every reason in its original position (including nil / "None"
	// codes) so callers can align reasons with the transaction operations. Item
	// images are never copied into CancellationReason.
	reasons := make([]customerrors.CancellationReason, 0, len(exc.CancellationReasons))
	for idx, reason := range exc.CancellationReasons {
		code := ""
		if reason.Code != nil {
			code = *reason.Code
		}
		reasons = append(reasons, customerrors.CancellationReason{
			Index:   idx,
			Code:    code,
			Message: aws.ToString(reason.Message),
		})
	}

	for idx, reason := range exc.CancellationReasons {
		if reason.Code == nil || *reason.Code == cancellationNoneCode {
			continue
		}
		// DynamoDB can report more than one genuine failure. Attribute the
		// transaction to the first real failure in operation order.

		opName := unknownOperationName
		if idx < len(b.operations) {
			opName = b.operations[idx].typ.String()
		}
		modelName := unknownOperationName
		if idx < len(b.operations) && b.operations[idx].model != nil {
			modelName = reflect.TypeOf(b.operations[idx].model).String()
		}

		baseErr := classifyTransactionCancellationCode(*reason.Code)
		if baseErr == nil {
			baseErr = customerrors.ErrTransactionFailed
		}

		return &customerrors.TransactionError{
			OperationIndex: idx,
			Operation:      opName,
			Model:          modelName,
			Reason:         aws.ToString(reason.Message),
			Err:            baseErr,
			Cause:          original,
			Reasons:        reasons,
		}
	}

	// No genuine failure (an empty reason list, or every entry is the "None"
	// placeholder). This stays a generic transaction failure that carries the
	// original cancellation and every reason, matching the TypeScript and Python
	// runtimes and never masquerading as a conditional conflict.
	return &customerrors.TransactionError{
		OperationIndex: -1,
		Err:            customerrors.ErrTransactionFailed,
		Cause:          original,
		Reasons:        reasons,
	}
}

func isRetryableReason(code string) bool {
	switch code {
	case "TransactionConflict", "ProvisionedThroughputExceeded", "ThrottlingError", "InternalServerError":
		return true
	default:
		return false
	}
}

func (t operationType) String() string {
	switch t {
	case opPut:
		return "Put"
	case opCreate:
		return "Create"
	case opUpdate:
		return "Update"
	case opUpdateWithBuilder:
		return "UpdateWithBuilder"
	case opDelete:
		return "Delete"
	case opConditionCheck:
		return "ConditionCheck"
	default:
		return "Unknown"
	}
}

func (b *Builder) partitionBuilderConditions(metadata *model.Metadata, conditions []core.TransactCondition) ([]core.TransactCondition, []rawCondition, error) {
	if len(conditions) == 0 {
		return nil, nil, nil
	}

	builderConds := make([]core.TransactCondition, 0, len(conditions))
	rawConds := make([]rawCondition, 0)

	for _, cond := range conditions {
		kind := cond.Kind
		if kind == "" {
			kind = core.TransactConditionKindField
		}

		if kind == core.TransactConditionKindExpression {
			rc, err := b.buildRawCondition(cond)
			if err != nil {
				return nil, nil, err
			}
			rawConds = append(rawConds, rc)
			continue
		}

		builderConds = append(builderConds, cond)
	}

	return builderConds, rawConds, nil
}

func (b *Builder) applyConditionsToUpdateBuilder(ub *query.UpdateBuilder, metadata *model.Metadata, conditions []core.TransactCondition) error {
	for _, cond := range conditions {
		kind := cond.Kind
		if kind == "" {
			kind = core.TransactConditionKindField
		}

		switch kind {
		case core.TransactConditionKindField:
			fieldName, err := b.resolveFieldName(metadata, cond.Field)
			if err != nil {
				return err
			}
			if cond.Operator == "" {
				return fmt.Errorf("operator required for condition on %s", fieldName)
			}
			ub.Condition(fieldName, cond.Operator, cond.Value)
		case core.TransactConditionKindPrimaryKeyExists:
			if err := b.addBuilderPrimaryKeyCondition(ub, metadata, "attribute_exists"); err != nil {
				return err
			}
		case core.TransactConditionKindPrimaryKeyNotExists:
			if err := b.addBuilderPrimaryKeyCondition(ub, metadata, "attribute_not_exists"); err != nil {
				return err
			}
		case core.TransactConditionKindVersionEquals:
			fieldName, err := b.resolveVersionFieldName(metadata)
			if err != nil {
				return err
			}
			ub.Condition(fieldName, "=", cond.Value)
		default:
			return fmt.Errorf("unsupported condition type %s for update builder", kind)
		}
	}
	return nil
}

func (b *Builder) addBuilderPrimaryKeyCondition(ub *query.UpdateBuilder, metadata *model.Metadata, operator string) error {
	if metadata == nil || metadata.PrimaryKey == nil || metadata.PrimaryKey.PartitionKey == nil {
		return errors.New("model is missing primary key metadata")
	}

	ub.Condition(metadata.PrimaryKey.PartitionKey.Name, operator, nil)
	if metadata.PrimaryKey.SortKey != nil {
		ub.Condition(metadata.PrimaryKey.SortKey.Name, operator, nil)
	}
	return nil
}

func (b *Builder) resolveFieldName(metadata *model.Metadata, field string) (string, error) {
	if metadata == nil {
		return field, nil
	}
	if field == "" {
		return "", errors.New("condition field cannot be empty")
	}

	if meta := metadata.Fields[field]; meta != nil {
		return meta.Name, nil
	}
	if meta := metadata.FieldsByDBName[field]; meta != nil {
		return meta.Name, nil
	}
	return field, nil
}

func (b *Builder) resolveVersionFieldName(metadata *model.Metadata) (string, error) {
	if metadata == nil {
		return "", errors.New("model metadata is required for version condition")
	}
	if metadata.VersionField != nil {
		return metadata.VersionField.Name, nil
	}
	if field := metadata.Fields["Version"]; field != nil {
		return field.Name, nil
	}
	return "", errors.New("model does not define a version field")
}

type metadataAdapter struct {
	meta *model.Metadata
}

func adaptMetadata(meta *model.Metadata) core.ModelMetadata {
	if meta == nil {
		return nil
	}
	return &metadataAdapter{meta: meta}
}

func (m *metadataAdapter) TableName() string {
	if m.meta == nil {
		return ""
	}
	return m.meta.TableName
}

func (m *metadataAdapter) PrimaryKey() core.KeySchema {
	if m.meta == nil || m.meta.PrimaryKey == nil {
		return core.KeySchema{}
	}

	var schema core.KeySchema
	if m.meta.PrimaryKey.PartitionKey != nil {
		schema.PartitionKey = m.meta.PrimaryKey.PartitionKey.Name
	}
	if m.meta.PrimaryKey.SortKey != nil {
		schema.SortKey = m.meta.PrimaryKey.SortKey.Name
	}
	return schema
}

func (m *metadataAdapter) Indexes() []core.IndexSchema {
	if m.meta == nil || len(m.meta.Indexes) == 0 {
		return nil
	}

	indexes := make([]core.IndexSchema, 0, len(m.meta.Indexes))
	for _, idx := range m.meta.Indexes {
		schema := core.IndexSchema{
			Name:           idx.Name,
			Type:           string(idx.Type),
			ProjectionType: idx.ProjectionType,
			ProjectedFields: append(
				[]string(nil),
				idx.ProjectedFields...,
			),
		}
		if idx.PartitionKey != nil {
			schema.PartitionKey = idx.PartitionKey.Name
		}
		if idx.SortKey != nil {
			schema.SortKey = idx.SortKey.Name
		}
		indexes = append(indexes, schema)
	}
	return indexes
}

func (m *metadataAdapter) AttributeMetadata(field string) *core.AttributeMetadata {
	if m.meta == nil {
		return nil
	}

	if attr := m.meta.Fields[field]; attr != nil {
		return convertFieldMetadata(attr)
	}
	if attr := m.meta.FieldsByDBName[field]; attr != nil {
		return convertFieldMetadata(attr)
	}
	return nil
}

func (m *metadataAdapter) VersionFieldName() string {
	if m.meta == nil {
		return ""
	}
	if m.meta.VersionField != nil {
		if m.meta.VersionField.DBName != "" {
			return m.meta.VersionField.DBName
		}
		return m.meta.VersionField.Name
	}
	return ""
}

func (m *metadataAdapter) WritePolicy() model.WritePolicy {
	if m.meta == nil {
		return model.DefaultWritePolicy()
	}
	return m.meta.WritePolicy
}

func convertFieldMetadata(field *model.FieldMetadata) *core.AttributeMetadata {
	if field == nil {
		return nil
	}

	var typeName string
	if field.Type != nil {
		typeName = field.Type.String()
	}

	meta := &core.AttributeMetadata{
		Name:         field.Name,
		Type:         typeName,
		DynamoDBName: field.DBName,
	}
	if len(field.Tags) > 0 {
		meta.Tags = make(map[string]string, len(field.Tags))
		for k, v := range field.Tags {
			meta.Tags[k] = v
		}
	}
	return meta
}

func cloneTransactConditions(conds []core.TransactCondition) []core.TransactCondition {
	if len(conds) == 0 {
		return nil
	}
	cloned := make([]core.TransactCondition, len(conds))
	for i, cond := range conds {
		copyCond := cond
		if cond.Values != nil {
			copyCond.Values = make(map[string]any, len(cond.Values))
			for k, v := range cond.Values {
				copyCond.Values[k] = v
			}
		}
		cloned[i] = copyCond
	}
	return cloned
}

type capturingUpdateExecutor struct {
	compiled     *core.CompiledQuery
	key          map[string]types.AttributeValue
	compilations int
	executed     bool
}

func (c *capturingUpdateExecutor) ExecuteQuery(*core.CompiledQuery, any) error {
	return errors.New("query execution not supported in transaction builder")
}

func (c *capturingUpdateExecutor) ExecuteScan(*core.CompiledQuery, any) error {
	return errors.New("scan execution not supported in transaction builder")
}

func (c *capturingUpdateExecutor) ExecuteUpdateItem(input *core.CompiledQuery, key map[string]types.AttributeValue) error {
	c.compilations++
	c.executed = true
	c.compiled = input
	c.key = key
	return nil
}

func (c *capturingUpdateExecutor) ExecuteUpdateItemWithResult(input *core.CompiledQuery, key map[string]types.AttributeValue) (*core.UpdateResult, error) {
	if err := c.ExecuteUpdateItem(input, key); err != nil {
		return nil, err
	}
	return &core.UpdateResult{}, nil
}
