// Package transaction provides atomic transaction support for TableTheory
package transaction

import (
	"context"
	stderrs "errors"
	"fmt"
	"io"
	"reflect"
	"strings"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/aws/smithy-go"

	"github.com/theory-cloud/tabletheory/v7/internal/encryption"
	"github.com/theory-cloud/tabletheory/v7/internal/reflectutil"
	"github.com/theory-cloud/tabletheory/v7/pkg/errors"
	"github.com/theory-cloud/tabletheory/v7/pkg/model"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	pkgTypes "github.com/theory-cloud/tabletheory/v7/pkg/types"
)

// Transaction represents a DynamoDB transaction
type Transaction struct {
	ctx       context.Context
	session   *session.Session
	registry  *model.Registry
	converter *pkgTypes.Converter
	err       error
	results   map[string]map[string]types.AttributeValue
	writes    []types.TransactWriteItem
	reads     []types.TransactGetItem
	// puts pairs each put with the model value that produced it, so the stored
	// creation time is resolved when the transaction commits — not while the
	// caller is still composing it — and the committed values are reported back.
	puts []storedPut
}

// NewTransaction creates a new transaction
func NewTransaction(session *session.Session, registry *model.Registry, converter *pkgTypes.Converter) *Transaction {
	return &Transaction{
		session:   session,
		registry:  registry,
		converter: converter,
		writes:    make([]types.TransactWriteItem, 0),
		reads:     make([]types.TransactGetItem, 0),
		results:   make(map[string]map[string]types.AttributeValue),
		ctx:       context.Background(),
	}
}

// WithContext sets the context for the transaction
func (tx *Transaction) WithContext(ctx context.Context) *Transaction {
	tx.ctx = ctx
	return tx
}

// Create adds a create operation to the transaction
func (tx *Transaction) Create(model any) (err error) {
	if tx.err != nil {
		return tx.err
	}
	defer func() {
		if err != nil && tx.err == nil {
			tx.err = err
		}
	}()

	metadata, err := tx.registry.GetMetadata(model)
	if err != nil {
		return fmt.Errorf("failed to get model metadata: %w", err)
	}

	// Marshal item
	item, err := tx.marshalItem(model, metadata)
	if err != nil {
		return fmt.Errorf("failed to marshal item: %w", err)
	}

	// Build condition expression to ensure item doesn't exist
	conditionExpression := "attribute_not_exists(#pk)"
	expressionAttributeNames := map[string]string{
		"#pk": metadata.PrimaryKey.PartitionKey.DBName,
	}

	// Add to transaction
	tx.writes = append(tx.writes, types.TransactWriteItem{
		Put: &types.Put{
			TableName:                aws.String(metadata.TableName),
			Item:                     item,
			ConditionExpression:      aws.String(conditionExpression),
			ExpressionAttributeNames: expressionAttributeNames,
		},
	})
	tx.puts = append(tx.puts, storedPut{model: model, metadata: metadata, item: item})

	return nil
}

// Update adds an update operation to the transaction
func (tx *Transaction) Update(model any) (err error) {
	if tx.err != nil {
		return tx.err
	}
	defer func() {
		if err != nil && tx.err == nil {
			tx.err = err
		}
	}()

	metadata, err := tx.registry.GetMetadata(model)
	if err != nil {
		return fmt.Errorf("failed to get model metadata: %w", err)
	}

	if encryptionErr := encryption.FailClosedIfEncryptedWithoutKMSKeyARN(tx.session, metadata); encryptionErr != nil {
		return encryptionErr
	}

	key, err := tx.extractPrimaryKey(model, metadata)
	if err != nil {
		return fmt.Errorf("failed to extract primary key: %w", err)
	}

	modelValue, err := modelStructValue(model)
	if err != nil {
		return err
	}

	setAssignments, expressionAttributeNames, expressionAttributeValues, err := tx.buildUpdateExpression(modelValue, metadata)
	if err != nil {
		return err
	}

	// Handle version field for optimistic locking
	conditionExpression, err := tx.applyVersionUpdate(modelValue, metadata, &setAssignments, expressionAttributeNames, expressionAttributeValues)
	if err != nil {
		return err
	}

	// Handle updated_at field
	if err := tx.applyUpdatedAtUpdate(metadata, &setAssignments, expressionAttributeNames, expressionAttributeValues); err != nil {
		return err
	}

	updateExpression := buildSetUpdateExpression(setAssignments)
	if updateExpression == "" {
		return errors.ErrNoUpdatableFields
	}

	if err := tx.encryptUpdateExpressionValues(metadata, key, updateExpression, expressionAttributeNames, expressionAttributeValues); err != nil {
		return err
	}

	updateItem := &types.Update{
		TableName:                 aws.String(metadata.TableName),
		Key:                       key,
		UpdateExpression:          aws.String(updateExpression),
		ExpressionAttributeNames:  expressionAttributeNames,
		ExpressionAttributeValues: expressionAttributeValues,
	}

	if conditionExpression != "" {
		updateItem.ConditionExpression = aws.String(conditionExpression)
	}

	// Add to transaction
	tx.writes = append(tx.writes, types.TransactWriteItem{
		Update: updateItem,
	})

	return nil
}

func (tx *Transaction) encryptUpdateExpressionValues(
	metadata *model.Metadata,
	key map[string]types.AttributeValue,
	updateExpression string,
	expressionAttributeNames map[string]string,
	expressionAttributeValues map[string]types.AttributeValue,
) error {
	if !encryption.MetadataHasEncryptedFields(metadata) || len(expressionAttributeValues) == 0 {
		return nil
	}

	cfg := tx.session.Config()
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
		svc = encryption.NewServiceFromAWSConfigWithRand(keyARN, tx.session.AWSConfig(), rng)
	}

	binding, err := encryption.NewRecordBindingFromKey(metadata.TableName, metadata, key)
	if err != nil {
		return fmt.Errorf("cannot bind encrypted update values to the record key: %w", err)
	}

	return encryption.EncryptUpdateExpressionValues(
		tx.ctx,
		svc,
		binding,
		metadata,
		updateExpression,
		expressionAttributeNames,
		expressionAttributeValues,
	)
}

func (tx *Transaction) buildUpdateExpression(modelValue reflect.Value, metadata *model.Metadata) ([]string, map[string]string, map[string]types.AttributeValue, error) {
	if err := rejectWriteOnceMutation(metadata, "transaction update"); err != nil {
		return nil, nil, nil, err
	}
	if err := rejectProtectedFieldMutation(metadata, fieldsMutatedByTransactionUpdate(modelValue, metadata)); err != nil {
		return nil, nil, nil, err
	}

	setAssignments := make([]string, 0)
	expressionAttributeNames := make(map[string]string)
	expressionAttributeValues := make(map[string]types.AttributeValue)

	for fieldName, fieldMeta := range metadata.Fields {
		if isLibraryManagedUpdateField(fieldMeta) {
			continue
		}

		fieldValue := modelValue.FieldByIndex(fieldMeta.IndexPath)
		if !fieldValue.IsValid() || (fieldMeta.OmitEmpty && reflectutil.IsSparseUpdateEmpty(fieldValue)) {
			continue
		}

		attrName := fmt.Sprintf("#f%d", len(setAssignments))
		attrValue := fmt.Sprintf(":v%d", len(setAssignments))

		expressionAttributeNames[attrName] = fieldMeta.DBName
		av, err := tx.converter.ToAttributeValue(fieldValue.Interface())
		if err != nil {
			return nil, nil, nil, fmt.Errorf("failed to convert field %s: %w", fieldName, err)
		}
		expressionAttributeValues[attrValue] = av

		setAssignments = append(setAssignments, attrName+" = "+attrValue)
	}

	return setAssignments, expressionAttributeNames, expressionAttributeValues, nil
}

func isLibraryManagedUpdateField(fieldMeta *model.FieldMetadata) bool {
	return fieldMeta == nil || fieldMeta.IsPK || fieldMeta.IsSK || fieldMeta.IsCreatedAt || fieldMeta.IsUpdatedAt || fieldMeta.IsVersion
}

func buildSetUpdateExpression(setAssignments []string) string {
	if len(setAssignments) == 0 {
		return ""
	}
	return "SET " + strings.Join(setAssignments, ", ")
}

func (tx *Transaction) applyVersionUpdate(
	modelValue reflect.Value,
	metadata *model.Metadata,
	setAssignments *[]string,
	expressionAttributeNames map[string]string,
	expressionAttributeValues map[string]types.AttributeValue,
) (string, error) {
	if metadata.VersionField == nil {
		return "", nil
	}

	versionValue := modelValue.FieldByIndex(metadata.VersionField.IndexPath)
	if !versionValue.IsValid() {
		return "", nil
	}

	currentVersion, err := reflectutil.VersionNumber(versionValue)
	if err != nil {
		return "", fmt.Errorf("failed to read current version: %w", err)
	}
	conditionExpression := "#ver = :currentVer"
	expressionAttributeNames["#ver"] = metadata.VersionField.DBName

	av, err := tx.converter.ToAttributeValue(currentVersion)
	if err != nil {
		return "", fmt.Errorf("failed to convert current version: %w", err)
	}
	expressionAttributeValues[":currentVer"] = av

	*setAssignments = append(*setAssignments, "#ver = :newVer")
	newAv, err := tx.converter.ToAttributeValue(currentVersion + 1)
	if err != nil {
		return "", fmt.Errorf("failed to convert new version: %w", err)
	}
	expressionAttributeValues[":newVer"] = newAv

	return conditionExpression, nil
}

func (tx *Transaction) applyUpdatedAtUpdate(
	metadata *model.Metadata,
	setAssignments *[]string,
	expressionAttributeNames map[string]string,
	expressionAttributeValues map[string]types.AttributeValue,
) error {
	if metadata.UpdatedAtField == nil {
		return nil
	}

	*setAssignments = append(*setAssignments, "#upd = :updTime")
	expressionAttributeNames["#upd"] = metadata.UpdatedAtField.DBName

	av, err := tx.converter.ToAttributeValue(tx.writeClock())
	if err != nil {
		return fmt.Errorf("failed to convert updated_at timestamp: %w", err)
	}
	expressionAttributeValues[":updTime"] = av
	return nil
}

// Delete adds a delete operation to the transaction
func (tx *Transaction) Delete(model any) (err error) {
	if tx.err != nil {
		return tx.err
	}
	defer func() {
		if err != nil && tx.err == nil {
			tx.err = err
		}
	}()

	metadata, err := tx.registry.GetMetadata(model)
	if err != nil {
		return fmt.Errorf("failed to get model metadata: %w", err)
	}
	if policyErr := rejectWriteOnceMutation(metadata, "transaction delete"); policyErr != nil {
		return policyErr
	}

	// Extract primary key
	key, err := tx.extractPrimaryKey(model, metadata)
	if err != nil {
		return fmt.Errorf("failed to extract primary key: %w", err)
	}

	// Build delete item
	deleteItem := &types.Delete{
		TableName: aws.String(metadata.TableName),
		Key:       key,
	}

	// Handle version field for optimistic locking
	if metadata.VersionField != nil {
		modelValue, err := modelStructValue(model)
		if err != nil {
			return err
		}
		versionValue, err := fieldByIndexPath(modelValue, metadata.VersionField.IndexPath)
		if err != nil {
			return fmt.Errorf("failed to read current version: %w", err)
		}

		if !versionValue.IsZero() {
			currentVersion, err := reflectutil.VersionNumber(versionValue)
			if err != nil {
				return fmt.Errorf("failed to read current version: %w", err)
			}

			deleteItem.ConditionExpression = aws.String("#ver = :ver")
			deleteItem.ExpressionAttributeNames = map[string]string{
				"#ver": metadata.VersionField.DBName,
			}

			av, err := tx.converter.ToAttributeValue(currentVersion)
			if err != nil {
				return fmt.Errorf("failed to convert version for delete condition: %w", err)
			}
			deleteItem.ExpressionAttributeValues = map[string]types.AttributeValue{
				":ver": av,
			}
		}
	}

	// Add to transaction
	tx.writes = append(tx.writes, types.TransactWriteItem{
		Delete: deleteItem,
	})

	return nil
}

// Get adds a get operation to the transaction
func (tx *Transaction) Get(model any, dest any) error {
	_ = dest

	metadata, err := tx.registry.GetMetadata(model)
	if err != nil {
		return fmt.Errorf("failed to get model metadata: %w", err)
	}

	// Extract primary key
	key, err := tx.extractPrimaryKey(model, metadata)
	if err != nil {
		return fmt.Errorf("failed to extract primary key: %w", err)
	}

	// Add to transaction
	tx.reads = append(tx.reads, types.TransactGetItem{
		Get: &types.Get{
			TableName: aws.String(metadata.TableName),
			Key:       key,
		},
	})

	// Store destination reference for later unmarshaling
	// In a real implementation, we'd need a better way to track this
	// For now, we'll handle it in Commit()

	return nil
}

// Commit executes the transaction
func (tx *Transaction) Commit() error {
	if tx.err != nil {
		return tx.err
	}

	// Execute writes if any
	if len(tx.writes) > 0 {
		client, err := tx.session.API()
		if err != nil {
			return fmt.Errorf("failed to get client for transaction commit: %w", err)
		}

		// Resolve the creation times of the puts that carry none against the items
		// they target, in one batched read that honors this transaction's
		// context, so a put that carries no creation time keeps the stored one.
		pending := make([]pendingCreationTime, 0, len(tx.puts))
		for _, put := range tx.puts {
			if entry, ok := pendingCreationTimeFor(put.model, put.metadata, put.item); ok {
				pending = append(pending, entry)
			}
		}
		if resolveErr := resolveCreationTimes(tx.ctx, client, pending); resolveErr != nil {
			return resolveErr
		}

		input := &dynamodb.TransactWriteItemsInput{
			TransactItems: tx.writes,
		}

		_, err = client.TransactWriteItems(tx.ctx, input)
		if err != nil {
			return tx.handleTransactionError(err)
		}

		// The transaction committed, so each put value holds the lifecycle
		// values its own write stored.
		for _, put := range tx.puts {
			recordStoredTimestamps(put.model, put.metadata, put.item)
		}
	}

	// Execute reads if any
	if len(tx.reads) > 0 {
		input := &dynamodb.TransactGetItemsInput{
			TransactItems: tx.reads,
		}

		client, err := tx.session.API()
		if err != nil {
			return fmt.Errorf("failed to get client for transaction reads: %w", err)
		}

		output, err := client.TransactGetItems(tx.ctx, input)
		if err != nil {
			return tx.handleTransactionError(err)
		}

		// Store results for retrieval
		for i, response := range output.Responses {
			if response.Item != nil && i < len(tx.reads) {
				// Store by table name and index
				key := fmt.Sprintf("%d", i)
				tx.results[key] = response.Item
			}
		}
	}

	return nil
}

// Rollback cancels the transaction (no-op for DynamoDB)
func (tx *Transaction) Rollback() error {
	// DynamoDB transactions are atomic - they either succeed or fail entirely
	// Clear any pending operations
	tx.writes = nil
	tx.reads = nil
	tx.results = make(map[string]map[string]types.AttributeValue)
	tx.err = nil
	return nil
}

// handleTransactionError converts DynamoDB transaction errors to domain errors.
//
// A cancellation surfaces as a *errors.TransactionError so the original DynamoDB
// exception stays recoverable through Cause and every cancellation reason stays
// available (in order) through Reasons. errors.Is still matches the same
// sentinels this entry point returned before (ErrConditionFailed,
// ErrTransactionConflict, ErrThrottled); errors.Is is the supported comparison,
// and the classification now attributes the FIRST genuine failure in operation
// order exactly like the Builder path.
func (tx *Transaction) handleTransactionError(err error) error {
	if err == nil {
		return nil
	}

	var conditionalFailed *types.ConditionalCheckFailedException
	if stderrs.As(err, &conditionalFailed) {
		return &errors.TransactionError{
			Err:            errors.ErrConditionFailed,
			OperationIndex: -1,
			Cause:          err,
		}
	}

	var canceled *types.TransactionCanceledException
	if stderrs.As(err, &canceled) {
		return tx.cancellationError(canceled, err)
	}

	var apiErr smithy.APIError
	if stderrs.As(err, &apiErr) {
		classification := classifyTransactionCancellationCode(apiErr.ErrorCode())
		if classification != nil {
			return &errors.TransactionError{
				Err:            classification,
				OperationIndex: -1,
				Cause:          err,
			}
		}
		switch apiErr.ErrorCode() {
		case "TransactionCanceledException", "TransactionCanceled":
			return fmt.Errorf("transaction canceled: %w", err)
		case "ValidationException":
			return fmt.Errorf("validation error: %w", err)
		}
	}

	return err
}

// cancellationError builds the TransactionError for a DynamoDB transaction
// cancellation. It preserves every reason in order and classifies from the
// first genuine failure (a code that is neither missing nor "None"), matching
// the Builder path.
func (tx *Transaction) cancellationError(canceled *types.TransactionCanceledException, original error) error {
	reasons := make([]errors.CancellationReason, 0, len(canceled.CancellationReasons))
	firstRealIndex := -1
	firstRealCode := ""
	firstRealMessage := ""

	for idx, reason := range canceled.CancellationReasons {
		code := ""
		if reason.Code != nil {
			code = *reason.Code
		}
		message := aws.ToString(reason.Message)
		reasons = append(reasons, errors.CancellationReason{Index: idx, Code: code, Message: message})

		if (code == "" || code == cancellationNoneCode) || firstRealIndex != -1 {
			continue
		}
		firstRealIndex = idx
		firstRealCode = code
		firstRealMessage = message
	}

	if firstRealIndex == -1 {
		// No genuine failure (an empty list, or every entry is the "None"
		// placeholder): a generic transaction failure that still preserves the
		// original cancellation, matching the Builder path and the TypeScript
		// and Python runtimes.
		return &errors.TransactionError{
			OperationIndex: -1,
			Err:            errors.ErrTransactionFailed,
			Cause:          original,
			Reasons:        reasons,
		}
	}

	classification := classifyTransactionCancellationCode(firstRealCode)
	if classification == nil {
		classification = errors.ErrTransactionFailed
	}

	return &errors.TransactionError{
		OperationIndex: firstRealIndex,
		Operation:      tx.operationNameAt(firstRealIndex),
		Model:          unknownOperationName,
		Reason:         firstRealMessage,
		Err:            classification,
		Cause:          original,
		Reasons:        reasons,
	}
}

// operationNameAt reports the transaction operation kind at a cancellation
// reason index, mirroring the Builder's operation labels.
func (tx *Transaction) operationNameAt(idx int) string {
	if tx == nil || idx < 0 || idx >= len(tx.writes) {
		return unknownOperationName
	}
	switch {
	case tx.writes[idx].Put != nil:
		return "Put"
	case tx.writes[idx].Update != nil:
		return "Update"
	case tx.writes[idx].Delete != nil:
		return "Delete"
	case tx.writes[idx].ConditionCheck != nil:
		return "ConditionCheck"
	default:
		return unknownOperationName
	}
}

// marshalItem converts a model to DynamoDB attribute values
func (tx *Transaction) marshalItem(model any, metadata *model.Metadata) (map[string]types.AttributeValue, error) {
	if err := encryption.FailClosedIfEncryptedWithoutKMSKeyARN(tx.session, metadata); err != nil {
		return nil, err
	}

	item, err := tx.marshalPlainItem(model, metadata)
	if err != nil {
		return nil, err
	}

	// A put writes the whole item, so it owns the managed lifecycle values: the
	// creation time is set once (carried, or resolved from the item when the
	// transaction commits) and the update time advances.
	if err := tx.applyManagedTimestamps(model, metadata, item); err != nil {
		return nil, err
	}

	if err := tx.encryptItemIfNeeded(metadata, item); err != nil {
		return nil, err
	}

	return item, nil
}

func (tx *Transaction) marshalPlainItem(model any, metadata *model.Metadata) (map[string]types.AttributeValue, error) {
	item := make(map[string]types.AttributeValue)

	modelValue, err := modelStructValue(model)
	if err != nil {
		return nil, err
	}

	for fieldName, fieldMeta := range metadata.Fields {
		fieldValue, err := fieldByIndexPath(modelValue, fieldMeta.IndexPath)
		if err != nil {
			return nil, fmt.Errorf("failed to read field %s: %w", fieldName, err)
		}

		// Apply the same DMS emptiness predicate used by query updates.
		if fieldMeta.OmitEmpty && reflectutil.IsEmpty(fieldValue) {
			continue
		}

		// Convert to attribute value
		av, err := tx.converter.ToAttributeValue(fieldValue.Interface())
		if err != nil {
			return nil, fmt.Errorf("failed to convert field %s: %w", fieldName, err)
		}

		// Skip null values
		if av == nil {
			continue
		}

		item[fieldMeta.DBName] = av
	}

	return item, nil
}

func (tx *Transaction) encryptItemIfNeeded(metadata *model.Metadata, item map[string]types.AttributeValue) error {
	if !encryption.MetadataHasEncryptedFields(metadata) || len(item) == 0 {
		return nil
	}

	cfg := tx.session.Config()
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
		svc = encryption.NewServiceFromAWSConfigWithRand(keyARN, tx.session.AWSConfig(), rng)
	}
	ctx := tx.ctx
	if ctx == nil {
		ctx = context.Background()
	}

	binding, err := encryption.NewRecordBindingFromKey(metadata.TableName, metadata, item)
	if err != nil {
		return fmt.Errorf("cannot bind encrypted fields to the record key: %w", err)
	}

	for _, fieldMeta := range metadata.Fields {
		if fieldMeta == nil || !fieldMeta.IsEncrypted {
			continue
		}
		av, ok := item[fieldMeta.DBName]
		if !ok {
			continue
		}

		encryptedAV, err := svc.EncryptAttributeValueWithBinding(ctx, binding, fieldMeta.DBName, av)
		if err != nil {
			return fmt.Errorf("failed to encrypt field %s: %w", fieldMeta.DBName, err)
		}
		item[fieldMeta.DBName] = encryptedAV
	}

	return nil
}

// extractPrimaryKey extracts the primary key from a model
func (tx *Transaction) extractPrimaryKey(model any, metadata *model.Metadata) (map[string]types.AttributeValue, error) {
	key := make(map[string]types.AttributeValue)

	modelValue, err := modelStructValue(model)
	if err != nil {
		return nil, err
	}

	// Extract partition key
	pkField := metadata.PrimaryKey.PartitionKey
	pkValue, err := fieldByIndexPath(modelValue, pkField.IndexPath)
	if err != nil {
		return nil, fmt.Errorf("failed to read partition key %s: %w", pkField.Name, err)
	}
	if pkValue.IsZero() {
		return nil, fmt.Errorf("partition key %s is empty", pkField.Name)
	}

	av, err := tx.converter.ToAttributeValue(pkValue.Interface())
	if err != nil {
		return nil, fmt.Errorf("failed to convert partition key: %w", err)
	}
	key[pkField.DBName] = av

	// Extract sort key if present
	if metadata.PrimaryKey.SortKey != nil {
		skField := metadata.PrimaryKey.SortKey
		skValue, err := fieldByIndexPath(modelValue, skField.IndexPath)
		if err != nil {
			return nil, fmt.Errorf("failed to read sort key %s: %w", skField.Name, err)
		}
		if skValue.IsZero() {
			return nil, fmt.Errorf("sort key %s is empty", skField.Name)
		}

		av, err := tx.converter.ToAttributeValue(skValue.Interface())
		if err != nil {
			return nil, fmt.Errorf("failed to convert sort key: %w", err)
		}
		key[skField.DBName] = av
	}

	return key, nil
}
