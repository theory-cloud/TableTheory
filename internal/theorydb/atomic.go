package theorydb

import (
	"context"
	"errors"
	"fmt"
	"reflect"
	"strconv"
	"strings"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
	"github.com/theory-cloud/tabletheory/v7/pkg/model"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
)

// The two primitives below are one UpdateItem each. They exist so a product
// never has to hand-write `ADD`/conditional `SET` strings: a per-partition
// sequence and a monotonic retention floor are the same two shapes every
// product was re-deriving, and getting the operator wrong is silent.
const (
	atomicAttributeRef = "#atomic_attribute"
	atomicOperandRef   = ":atomic_operand"
)

// atomicTarget is the resolved table, primary key and attribute name one
// primitive operates on. Resolution validates the attribute against the model
// so a typo or an unsafe attribute is an error before the request is built,
// rather than a new attribute silently appearing in the item.
type atomicTarget struct {
	key       map[string]types.AttributeValue
	tableName string
	attribute string
}

// Increment atomically adds by to attribute on the item identified by model's
// primary key and returns the value the write produced.
//
// DynamoDB performs the addition inside the UpdateItem, so there is no
// read-modify-write and concurrent increments cannot lose each other. An absent
// attribute is treated as a counter that has not been incremented yet: DynamoDB
// initializes it to by. The item does not need to exist.
func (db *DB) Increment(ctx context.Context, model any, attribute string, by int64) (int64, error) {
	target, err := db.resolveAtomicTarget(model, attribute)
	if err != nil {
		return 0, err
	}

	client, err := db.atomicClient()
	if err != nil {
		return 0, err
	}

	out, err := client.UpdateItem(atomicContext(ctx, db), &dynamodb.UpdateItemInput{
		TableName: aws.String(target.tableName),
		Key:       target.key,
		UpdateExpression: aws.String(fmt.Sprintf(
			"ADD %s %s", atomicAttributeRef, atomicOperandRef,
		)),
		ExpressionAttributeNames: map[string]string{
			atomicAttributeRef: target.attribute,
		},
		ExpressionAttributeValues: map[string]types.AttributeValue{
			atomicOperandRef: &types.AttributeValueMemberN{Value: strconv.FormatInt(by, 10)},
		},
		ReturnValues: types.ReturnValueUpdatedNew,
	})
	if err != nil {
		return 0, fmt.Errorf("increment %s: %w", target.attribute, err)
	}

	return atomicValueFromOutput(out.Attributes, target.attribute)
}

// Advance moves attribute to value only when that moves it forward, and reports
// whether this call moved it.
//
// The write is conditional on the attribute being absent or smaller, so a
// concurrent writer that already moved the floor further makes this call a
// no-op instead of a regression: a retention floor may be advanced by any
// number of writers and can never move backwards. A no-op reports
// Advanced=false with the value the attribute holds; it is never an error, so a
// caller can advance in a loop without treating a lost race as a failure.
//
// The reported value of a no-op comes from a read after the condition failed.
// That read only reports: it never participates in the decision, which DynamoDB
// already made atomically.
func (db *DB) Advance(ctx context.Context, model any, attribute string, value int64) (core.AdvanceResult, error) {
	target, err := db.resolveAtomicTarget(model, attribute)
	if err != nil {
		return core.AdvanceResult{}, err
	}

	client, err := db.atomicClient()
	if err != nil {
		return core.AdvanceResult{}, err
	}

	operand := &types.AttributeValueMemberN{Value: strconv.FormatInt(value, 10)}
	out, err := client.UpdateItem(atomicContext(ctx, db), &dynamodb.UpdateItemInput{
		TableName: aws.String(target.tableName),
		Key:       target.key,
		UpdateExpression: aws.String(fmt.Sprintf(
			"SET %s = %s", atomicAttributeRef, atomicOperandRef,
		)),
		ConditionExpression: aws.String(fmt.Sprintf(
			"attribute_not_exists(%s) OR %s < %s", atomicAttributeRef, atomicAttributeRef, atomicOperandRef,
		)),
		ExpressionAttributeNames: map[string]string{
			atomicAttributeRef: target.attribute,
		},
		ExpressionAttributeValues: map[string]types.AttributeValue{
			atomicOperandRef: operand,
		},
		ReturnValues: types.ReturnValueUpdatedNew,
	})
	if err == nil {
		advanced, valueErr := atomicValueFromOutput(out.Attributes, target.attribute)
		if valueErr != nil {
			return core.AdvanceResult{}, valueErr
		}
		return core.AdvanceResult{Advanced: true, Value: advanced}, nil
	}

	if !isConditionalCheckFailure(err) {
		return core.AdvanceResult{}, fmt.Errorf("advance %s: %w", target.attribute, err)
	}

	held, readErr := db.atomicRead(ctx, target)
	if readErr != nil {
		return core.AdvanceResult{}, readErr
	}
	return core.AdvanceResult{Advanced: false, Value: held}, nil
}

// atomicRead reports the value the attribute currently holds. It reports only;
// it is never the basis of a decision.
func (db *DB) atomicRead(ctx context.Context, target atomicTarget) (int64, error) {
	client, err := db.atomicClient()
	if err != nil {
		return 0, err
	}

	out, err := client.GetItem(atomicContext(ctx, db), &dynamodb.GetItemInput{
		TableName:            aws.String(target.tableName),
		Key:                  target.key,
		ConsistentRead:       aws.Bool(true),
		ProjectionExpression: aws.String(atomicAttributeRef),
		ExpressionAttributeNames: map[string]string{
			atomicAttributeRef: target.attribute,
		},
	})
	if err != nil {
		return 0, fmt.Errorf("read %s after a no-op advance: %w", target.attribute, err)
	}
	return atomicValueFromOutput(out.Item, target.attribute)
}

// resolveAtomicTarget validates the attribute against the model and extracts
// the primary key from the model value.
func (db *DB) resolveAtomicTarget(model any, attribute string) (atomicTarget, error) {
	if db == nil {
		return atomicTarget{}, fmt.Errorf("%w: database is nil", theorydbErrors.ErrInvalidModel)
	}
	if err := db.registry.Register(model); err != nil {
		return atomicTarget{}, fmt.Errorf("failed to register model %T: %w", model, err)
	}
	metadata, err := db.registry.GetMetadata(model)
	if err != nil {
		return atomicTarget{}, err
	}

	attributeName, err := atomicAttributeName(metadata, attribute)
	if err != nil {
		return atomicTarget{}, err
	}
	if policyErr := atomicWritePolicyError(metadata, attributeName); policyErr != nil {
		return atomicTarget{}, policyErr
	}

	key, err := db.atomicPrimaryKey(model, metadata)
	if err != nil {
		return atomicTarget{}, err
	}

	return atomicTarget{
		tableName: metadata.TableName,
		attribute: attributeName,
		key:       key,
	}, nil
}

// atomicAttributeName resolves a Go field name or DynamoDB attribute name to
// the stored attribute name, refusing attributes these primitives must never
// rewrite.
func atomicAttributeName(metadata *model.Metadata, attribute string) (string, error) {
	if metadata == nil || metadata.PrimaryKey == nil || metadata.PrimaryKey.PartitionKey == nil {
		return "", fmt.Errorf("%w: model metadata is incomplete", theorydbErrors.ErrInvalidModel)
	}

	fieldMeta := metadata.Fields[attribute]
	if fieldMeta == nil {
		fieldMeta = metadata.FieldsByDBName[attribute]
	}
	if fieldMeta == nil {
		return "", fmt.Errorf("%w: unknown attribute %q", theorydbErrors.ErrInvalidModel, attribute)
	}

	switch {
	case fieldMeta.IsPK || fieldMeta.IsSK:
		return "", fmt.Errorf("%w: %s is part of the primary key", theorydbErrors.ErrInvalidModel, fieldMeta.Name)
	case fieldMeta.IsVersion:
		return "", fmt.Errorf("%w: %s is the optimistic-lock version field", theorydbErrors.ErrInvalidModel, fieldMeta.Name)
	case fieldMeta.IsCreatedAt, fieldMeta.IsUpdatedAt:
		return "", fmt.Errorf("%w: %s is a managed lifecycle timestamp", theorydbErrors.ErrInvalidModel, fieldMeta.Name)
	case fieldMeta.IsTTL:
		return "", fmt.Errorf("%w: %s is the TTL attribute", theorydbErrors.ErrInvalidModel, fieldMeta.Name)
	case fieldMeta.IsEncrypted:
		return "", fmt.Errorf("%w: %s is an encrypted field", theorydbErrors.ErrInvalidModel, fieldMeta.Name)
	}

	if !isAtomicNumericType(fieldMeta.Type) {
		return "", fmt.Errorf(
			"%w: %s must be a numeric attribute, found %s",
			theorydbErrors.ErrInvalidModel, fieldMeta.Name, fieldMeta.Type,
		)
	}

	return fieldMeta.DBName, nil
}

// atomicWritePolicyError applies the model's declared mutation policy to an
// atomic write.
//
// The primitives are generic high-level write APIs, and the model contract is
// that `write_once` models may be created but not mutated, and that a declared
// protected attribute never changes through a generic mutation. The query,
// transaction and batch writers already refuse both; without this the same model
// was mutable through Increment and Advance, which is the narrowest possible way
// around a policy the model author declared.
func atomicWritePolicyError(metadata *model.Metadata, attributeName string) error {
	if metadata == nil {
		return nil
	}
	if metadata.WritePolicy.Mode == model.WritePolicyModeWriteOnce {
		return fmt.Errorf("%w: atomic write to %s", theorydbErrors.ErrImmutableModelMutation, attributeName)
	}
	for _, protected := range metadata.WritePolicy.ProtectedAttributes {
		if strings.TrimSpace(protected) == attributeName {
			return fmt.Errorf("%w: %s", theorydbErrors.ErrProtectedFieldMutation, attributeName)
		}
	}
	return nil
}

// isAtomicNumericType reports whether a Go field marshals to a DynamoDB number,
// which is the only type ADD and the forward comparison are defined on.
func isAtomicNumericType(typ reflect.Type) bool {
	if typ == nil {
		return false
	}
	switch typ.Kind() {
	case reflect.Int, reflect.Int8, reflect.Int16, reflect.Int32, reflect.Int64,
		reflect.Uint, reflect.Uint8, reflect.Uint16, reflect.Uint32, reflect.Uint64,
		reflect.Float32, reflect.Float64:
		return true
	default:
		return false
	}
}

// atomicPrimaryKey mirrors the transaction writer's key extraction so a counter
// addresses exactly the item a Get or a Create would address.
func (db *DB) atomicPrimaryKey(item any, metadata *model.Metadata) (map[string]types.AttributeValue, error) {
	modelValue := reflect.ValueOf(item)
	if modelValue.Kind() == reflect.Pointer {
		if modelValue.IsNil() {
			return nil, fmt.Errorf("%w: model cannot be nil", theorydbErrors.ErrInvalidModel)
		}
		modelValue = modelValue.Elem()
	}
	if modelValue.Kind() != reflect.Struct {
		return nil, fmt.Errorf("%w: model must be a struct or pointer to struct", theorydbErrors.ErrInvalidModel)
	}

	key := make(map[string]types.AttributeValue, 2)
	keyFields := []*model.FieldMetadata{metadata.PrimaryKey.PartitionKey, metadata.PrimaryKey.SortKey}
	for _, fieldMeta := range keyFields {
		if fieldMeta == nil {
			continue
		}
		fieldValue, err := modelValue.FieldByIndexErr(fieldMeta.IndexPath)
		if err != nil {
			return nil, fmt.Errorf("failed to read key field %s: %w", fieldMeta.Name, err)
		}
		if fieldValue.IsZero() {
			return nil, fmt.Errorf("%w: key field %s is empty", theorydbErrors.ErrInvalidModel, fieldMeta.Name)
		}
		av, err := db.converter.ToAttributeValue(fieldValue.Interface())
		if err != nil {
			return nil, fmt.Errorf("failed to convert key field %s: %w", fieldMeta.Name, err)
		}
		key[fieldMeta.DBName] = av
	}
	return key, nil
}

// atomicValueFromOutput reads the numeric attribute out of an UpdateItem or
// GetItem result.
func atomicValueFromOutput(attributes map[string]types.AttributeValue, attribute string) (int64, error) {
	av, ok := attributes[attribute]
	if !ok {
		return 0, nil
	}
	number, ok := av.(*types.AttributeValueMemberN)
	if !ok {
		return 0, fmt.Errorf("%w: attribute %s is not a number", theorydbErrors.ErrInvalidModel, attribute)
	}
	value, err := strconv.ParseInt(number.Value, 10, 64)
	if err != nil {
		return 0, fmt.Errorf("%w: attribute %s is not an integer: %s", theorydbErrors.ErrInvalidModel, attribute, number.Value)
	}
	return value, nil
}

func isConditionalCheckFailure(err error) bool {
	var failed *types.ConditionalCheckFailedException
	if errors.As(err, &failed) {
		return true
	}
	return errors.Is(err, theorydbErrors.ErrConditionFailed)
}

// atomicClient returns the injected DynamoDB seam so the primitives run against
// the same client, and therefore the same fake and the same endpoint, as every
// other operation.
func (db *DB) atomicClient() (session.DynamoDBAPI, error) {
	if db == nil || db.session == nil {
		return nil, fmt.Errorf("%w: no DynamoDB session", theorydbErrors.ErrInvalidModel)
	}
	return db.session.API()
}

func atomicContext(ctx context.Context, db *DB) context.Context {
	if ctx != nil {
		return ctx
	}
	if db != nil && db.ctx != nil {
		return db.ctx
	}
	return context.Background()
}
