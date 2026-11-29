package transaction

import (
	"context"
	"errors"
	"fmt"
	"reflect"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/theory-cloud/tabletheory/v7/internal/managedtime"
	"github.com/theory-cloud/tabletheory/v7/pkg/model"
)

// Managed lifecycle timestamps on a transactional put.
//
// A transactional put is a put: it writes the whole item, so it must set an
// item's creation time once exactly as a single put does — a value that carries
// a creation time keeps it, a value that carries none takes the creation time
// the item already stores, and only a write the item does not answer for takes
// the clock. Writing the model's zero timestamp here would overwrite the stored
// creation time with a zero one, which is why this lives beside the write rather
// than in the model's marshal.
//
// Everything language-neutral about the rule lives in
// contract-tests/serialization/lifecycle-timestamps.yml.

// writeClock is the instant this write stamps. One read per write, so the
// creating write stamps created_at and updated_at from the same instant.
func (tx *Transaction) writeClock() time.Time {
	if tx != nil && tx.session != nil {
		if cfg := tx.session.Config(); cfg != nil {
			return managedtime.Now(cfg.Now)
		}
	}
	return managedtime.Now(nil)
}

// applyManagedTimestamps stamps the managed lifecycle attributes onto the item a
// transactional put is about to write.
func (tx *Transaction) applyManagedTimestamps(value any, metadata *model.Metadata, item map[string]types.AttributeValue) error {
	createdAtField, updatedAtField := lifecycleFields(metadata)
	if createdAtField == nil && updatedAtField == nil {
		return nil
	}

	modelValue, err := modelStructValue(value)
	if err != nil {
		return err
	}

	now := tx.writeClock()

	if createdAtField != nil {
		field, fieldErr := fieldByIndexPath(modelValue, createdAtField.IndexPath)
		if fieldErr != nil {
			return fmt.Errorf("failed to read field %s: %w", createdAtField.DBName, fieldErr)
		}
		if field.Type() == reflect.TypeOf(time.Time{}) {
			value := now
			if carried, ok := field.Interface().(time.Time); ok && !carried.IsZero() {
				value = carried
			}
			av, convErr := tx.converter.ToAttributeValue(value)
			if convErr != nil {
				return fmt.Errorf("failed to convert field %s: %w", createdAtField.DBName, convErr)
			}
			item[createdAtField.DBName] = av
		}
	}

	if updatedAtField != nil {
		av, convErr := tx.converter.ToAttributeValue(now)
		if convErr != nil {
			return fmt.Errorf("failed to convert field %s: %w", updatedAtField.DBName, convErr)
		}
		item[updatedAtField.DBName] = av
	}

	return nil
}

// resolveStoredCreatedAt gives a transactional put that carries no creation time
// the one the item already stores, so the creation time is a property of the
// write and not of the value the caller happens to hold.
func (tx *Transaction) resolveStoredCreatedAt(value any, metadata *model.Metadata, item map[string]types.AttributeValue) error {
	createdAtField, _ := lifecycleFields(metadata)
	if createdAtField == nil || len(item) == 0 || tx == nil || tx.session == nil {
		return nil
	}

	carried, ok := carriedCreationTime(value, createdAtField)
	if !ok || !carried.IsZero() {
		return nil
	}

	key, ok := primaryKeyAttributeValues(metadata, item)
	if !ok {
		return nil
	}

	stored, ok, err := tx.storedCreatedAt(metadata, createdAtField, key)
	if err != nil || !ok {
		return err
	}

	item[createdAtField.DBName] = &types.AttributeValueMemberS{Value: stored}
	return nil
}

// carriedCreationTime reads the creation time a model value supplies, and false
// when the model's creation-time field is not a time.Time.
func carriedCreationTime(value any, field *model.FieldMetadata) (time.Time, bool) {
	modelValue, err := modelStructValue(value)
	if err != nil {
		return time.Time{}, false
	}
	fieldValue, err := fieldByIndexPath(modelValue, field.IndexPath)
	if err != nil || fieldValue.Type() != reflect.TypeOf(time.Time{}) {
		return time.Time{}, false
	}
	carried, ok := fieldValue.Interface().(time.Time)
	return carried, ok
}

// storedCreatedAt reads the creation time the item already stores, and false
// when it stores none.
func (tx *Transaction) storedCreatedAt(
	metadata *model.Metadata,
	createdAtField *model.FieldMetadata,
	key map[string]types.AttributeValue,
) (string, bool, error) {
	client, err := tx.session.API()
	if err != nil {
		return "", false, fmt.Errorf("failed to get client to resolve the stored creation time: %w", err)
	}

	ctx := tx.ctx
	if ctx == nil {
		ctx = context.Background()
	}

	out, err := client.GetItem(ctx, &dynamodb.GetItemInput{
		TableName:                aws.String(metadata.TableName),
		Key:                      key,
		ConsistentRead:           aws.Bool(true),
		ProjectionExpression:     aws.String("#created_at"),
		ExpressionAttributeNames: map[string]string{"#created_at": createdAtField.DBName},
	})
	if err != nil {
		var notFound *types.ResourceNotFoundException
		if errors.As(err, &notFound) {
			// A table the read cannot see is reported by the write, not here.
			return "", false, nil
		}
		return "", false, fmt.Errorf("failed to resolve the stored creation time for %s: %w", createdAtField.DBName, err)
	}
	if out == nil || out.Item == nil {
		// No item yet: this write is the creation.
		return "", false, nil
	}

	stored, ok := out.Item[createdAtField.DBName].(*types.AttributeValueMemberS)
	if !ok || stored.Value == "" {
		return "", false, nil
	}
	return stored.Value, true, nil
}

// recordStoredTimestamps reports the lifecycle values a committed put stored
// back into the model value that produced it, so writing that value again
// carries them.
func recordStoredTimestamps(value any, metadata *model.Metadata, item map[string]types.AttributeValue) {
	createdAtField, updatedAtField := lifecycleFields(metadata)
	if createdAtField == nil && updatedAtField == nil {
		return
	}

	modelValue, err := modelStructValue(value)
	if err != nil {
		return
	}

	for _, fieldMeta := range []*model.FieldMetadata{createdAtField, updatedAtField} {
		if fieldMeta == nil {
			continue
		}
		field, fieldErr := fieldByIndexPath(modelValue, fieldMeta.IndexPath)
		if fieldErr != nil || !field.CanSet() || field.Type() != reflect.TypeOf(time.Time{}) {
			continue
		}
		stored, ok := item[fieldMeta.DBName].(*types.AttributeValueMemberS)
		if !ok || stored.Value == "" {
			continue
		}
		parsed, parseErr := time.Parse(time.RFC3339Nano, stored.Value)
		if parseErr != nil {
			continue
		}
		field.Set(reflect.ValueOf(parsed))
	}
}

func lifecycleFields(metadata *model.Metadata) (*model.FieldMetadata, *model.FieldMetadata) {
	if metadata == nil {
		return nil, nil
	}
	return metadata.CreatedAtField, metadata.UpdatedAtField
}

func primaryKeyAttributeValues(metadata *model.Metadata, item map[string]types.AttributeValue) (map[string]types.AttributeValue, bool) {
	if metadata == nil || metadata.PrimaryKey == nil || metadata.PrimaryKey.PartitionKey == nil {
		return nil, false
	}

	partitionKeyName := metadata.PrimaryKey.PartitionKey.DBName
	if partitionKeyName == "" {
		return nil, false
	}

	key := make(map[string]types.AttributeValue, 2)
	partitionKey, ok := item[partitionKeyName]
	if !ok {
		return nil, false
	}
	key[partitionKeyName] = partitionKey

	if metadata.PrimaryKey.SortKey != nil && metadata.PrimaryKey.SortKey.DBName != "" {
		sortKeyName := metadata.PrimaryKey.SortKey.DBName
		sortKey, ok := item[sortKeyName]
		if !ok {
			return nil, false
		}
		key[sortKeyName] = sortKey
	}

	return key, true
}
