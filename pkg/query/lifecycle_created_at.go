package query

import (
	"errors"
	"fmt"
	"reflect"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
	"github.com/theory-cloud/tabletheory/v7/pkg/model"
)

// resolveStoredCreatedAt gives a managed write the creation time the item
// already stores, so writing an item once is what sets its creation time and no
// later write can move it.
//
// The rule is a property of the write, not of the value the caller holds: a
// value that carries a creation time carries that item's creation time (the
// contract keeps a caller-supplied value verbatim), and a value that carries
// none asks the item instead of inventing one. Only a write the item does not
// answer for — the write that creates it — takes this write's clock. Identity,
// equality and hashing of model values play no part, so a copy, a reload, a
// literal or a value this runtime never saw all behave the same way.
//
// Every put path calls this before it writes — a single put, a batch create, a
// batch write and a transactional put — which is what makes the guarantee hold
// for all of them rather than for the path that happened to be tested. The
// marshaled item is updated in place, so the resolved value is what the write
// stores and what recordStoredTimestamps then reports back into the model.
//
// A managed write whose stored creation time cannot be read fails instead of
// inventing one: refusing the write keeps the item's creation time intact, while
// guessing would move it.
func (q *Query) resolveStoredCreatedAt(model any, item map[string]types.AttributeValue) error {
	if q == nil || q.rawMetadata == nil || q.rawMetadata.CreatedAtField == nil || len(item) == 0 {
		return nil
	}

	attributeName := q.rawMetadata.CreatedAtField.DBName
	if attributeName == "" {
		return nil
	}

	carried, ok := carriedCreatedAt(model, q.rawMetadata.CreatedAtField.IndexPath)
	if !ok || !carried.IsZero() {
		// A value that supplies its own creation time is stored verbatim; a model
		// whose creation-time field is not a time.Time is left alone entirely.
		return nil
	}

	getExecutor, ok := q.executor.(GetItemExecutor)
	if !ok {
		// The executor cannot read, so the write keeps the behavior of a runtime
		// without the capability instead of inventing a second code path.
		return nil
	}

	key, ok := q.primaryKeyFromItem(item)
	if !ok {
		return nil
	}

	compiled := &core.CompiledQuery{
		Operation:                "GetItem",
		TableName:                q.metadata.TableName(),
		ProjectionExpression:     "#created_at",
		ExpressionAttributeNames: map[string]string{"#created_at": attributeName},
		ConsistentRead:           aws.Bool(true),
	}

	storedItem := make(map[string]types.AttributeValue)
	if err := getExecutor.ExecuteGetItem(compiled, key, &storedItem); err != nil {
		if errors.Is(err, theorydbErrors.ErrItemNotFound) || missingTable(err) {
			// Nothing stored yet: this write is the creation, and a table the
			// read cannot see is reported by the write that needs it.
			return nil
		}
		return fmt.Errorf("failed to resolve the stored creation time for %s: %w", attributeName, err)
	}

	stored, ok := storedItem[attributeName].(*types.AttributeValueMemberS)
	if !ok || stored.Value == "" {
		return nil
	}

	item[attributeName] = &types.AttributeValueMemberS{Value: stored.Value}
	return nil
}

// missingTable reports the read of a table that does not exist, which leaves the
// write to report it: the resolution is not the operation the caller asked for.
func missingTable(err error) bool {
	var notFound *types.ResourceNotFoundException
	return errors.As(err, &notFound)
}

// carriedCreatedAt reads the creation time a model value carries.
func carriedCreatedAt(model any, indexPath []int) (time.Time, bool) {
	modelValue := reflect.ValueOf(model)
	if !modelValue.IsValid() {
		return time.Time{}, false
	}
	for modelValue.Kind() == reflect.Pointer {
		if modelValue.IsNil() {
			return time.Time{}, false
		}
		modelValue = modelValue.Elem()
	}
	if modelValue.Kind() != reflect.Struct {
		return time.Time{}, false
	}

	field, ok := fieldAtIndexPath(modelValue, indexPath)
	if !ok || field.Type() != reflect.TypeOf(time.Time{}) {
		return time.Time{}, false
	}
	carried, ok := field.Interface().(time.Time)
	if !ok {
		return time.Time{}, false
	}
	return carried, true
}

// fieldAtIndexPath resolves a metadata field path on a model value, and false
// when the path does not resolve on that value. A model whose metadata was
// registered for another type must be reported rather than dereferenced.
func fieldAtIndexPath(modelValue reflect.Value, indexPath []int) (reflect.Value, bool) {
	if len(indexPath) == 0 {
		return reflect.Value{}, false
	}

	field := modelValue
	for _, index := range indexPath {
		if field.Kind() != reflect.Struct || index < 0 || index >= field.NumField() {
			return reflect.Value{}, false
		}
		field = field.Field(index)
	}
	return field, true
}

// primaryKeyFromItem reads the primary key of the item a write is about to
// store, so the resolution reads exactly the item that write targets.
func (q *Query) primaryKeyFromItem(item map[string]types.AttributeValue) (map[string]types.AttributeValue, bool) {
	if q.metadata == nil {
		return nil, false
	}

	primaryKey := q.metadata.PrimaryKey()
	if primaryKey.PartitionKey == "" {
		return nil, false
	}

	key := make(map[string]types.AttributeValue, 2)
	partitionKey, ok := item[primaryKey.PartitionKey]
	if !ok {
		return nil, false
	}
	key[primaryKey.PartitionKey] = partitionKey

	if primaryKey.SortKey != "" {
		sortKey, ok := item[primaryKey.SortKey]
		if !ok {
			return nil, false
		}
		key[primaryKey.SortKey] = sortKey
	}

	return key, true
}

// recordStoredTimestamps writes the lifecycle values a write stored back into
// the model value that produced it, so the caller's next write of the same
// value carries them instead of resolving them again.
//
// This is the convenience half of set-once, never the guarantee: the resolution
// above is what preserves the creation time for a value that carries nothing,
// so a runtime that cannot write back — a frozen Python model, for instance —
// keeps the same guarantee. Only the managed lifecycle fields are touched, and
// only from the values the write actually stored.
func (q *Query) recordStoredTimestamps(model any, item map[string]types.AttributeValue) {
	if q == nil || q.rawMetadata == nil || len(item) == 0 {
		return
	}

	modelValue := reflect.ValueOf(model)
	if !modelValue.IsValid() {
		return
	}
	for modelValue.Kind() == reflect.Pointer {
		if modelValue.IsNil() {
			return
		}
		modelValue = modelValue.Elem()
	}
	if modelValue.Kind() != reflect.Struct {
		return
	}

	for _, fieldMeta := range q.rawMetadata.Fields {
		setStoredTimestamp(modelValue, item, fieldMeta)
	}
}

// setStoredTimestamp reports one managed lifecycle value the write stored back
// into the model value, when the value has a settable time field for it.
func setStoredTimestamp(modelValue reflect.Value, item map[string]types.AttributeValue, fieldMeta *model.FieldMetadata) {
	if fieldMeta == nil || (!fieldMeta.IsCreatedAt && !fieldMeta.IsUpdatedAt) {
		return
	}

	field, ok := fieldAtIndexPath(modelValue, fieldMeta.IndexPath)
	if !ok || !field.CanSet() || field.Type() != reflect.TypeOf(time.Time{}) {
		return
	}
	if stored, ok := lifecycleTimeInItem(item, fieldMeta.DBName); ok {
		field.Set(reflect.ValueOf(stored))
	}
}

// marshaledPut pairs a model value with the item its write produced, so the
// stored lifecycle values can be reported back to the value that produced them
// once the write is durable.
type marshaledPut struct {
	model any
	item  map[string]types.AttributeValue
}

// recordBatchStoredTimestamps reports the lifecycle values each item of a
// durable batch write stored back into the value that produced it.
func (q *Query) recordBatchStoredTimestamps(puts []marshaledPut) {
	for _, put := range puts {
		q.recordStoredTimestamps(put.model, put.item)
	}
}
