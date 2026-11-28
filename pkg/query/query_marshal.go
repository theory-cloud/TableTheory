package query

import (
	"fmt"
	"reflect"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	"github.com/theory-cloud/tabletheory/v7/internal/expr"
	"github.com/theory-cloud/tabletheory/v7/internal/fieldcodec"
	"github.com/theory-cloud/tabletheory/v7/internal/reflectutil"
	"github.com/theory-cloud/tabletheory/v7/pkg/model"
)

func (q *Query) marshalItem(item any) (map[string]types.AttributeValue, error) {
	if q == nil {
		return nil, fmt.Errorf("query cannot be nil")
	}

	if q.rawMetadata != nil {
		if q.marshaler != nil {
			return q.marshaler.MarshalItem(item, q.rawMetadata)
		}
		return q.marshalItemReflect(item)
	}

	return q.marshalItemTagged(item)
}

func (q *Query) marshalItemReflect(item any) (map[string]types.AttributeValue, error) {
	if q == nil || q.rawMetadata == nil {
		return nil, fmt.Errorf("model metadata is required for reflection marshal")
	}

	modelValue := reflect.ValueOf(item)
	if modelValue.Kind() == reflect.Pointer {
		if modelValue.IsNil() {
			return nil, fmt.Errorf("item cannot be nil")
		}
		modelValue = modelValue.Elem()
	}
	if modelValue.Kind() != reflect.Struct {
		return nil, fmt.Errorf("item must be a struct or pointer to struct")
	}

	itemMap := make(map[string]types.AttributeValue)
	now := time.Now()

	for _, fieldMeta := range q.rawMetadata.Fields {
		if fieldMeta == nil {
			continue
		}

		av, skip, err := q.marshalFieldValueReflect(modelValue, fieldMeta, now)
		if err != nil {
			return nil, err
		}
		if skip {
			continue
		}
		itemMap[fieldMeta.DBName] = av
	}

	return itemMap, nil
}

func (q *Query) marshalFieldValueReflect(modelValue reflect.Value, fieldMeta *model.FieldMetadata, now time.Time) (types.AttributeValue, bool, error) {
	fieldValue := modelValue.FieldByIndex(fieldMeta.IndexPath)
	if fieldMeta.OmitEmpty && reflectutil.IsEmpty(fieldValue) {
		return nil, true, nil
	}

	valueToConvert, err := q.marshalFieldSourceValue(fieldMeta, fieldValue, now)
	if err != nil {
		return nil, false, err
	}

	av, err := q.marshalAttributeValue(fieldMeta, valueToConvert)
	if err != nil {
		return nil, false, fmt.Errorf("failed to convert field %s: %w", fieldMeta.DBName, err)
	}

	if _, isNull := av.(*types.AttributeValueMemberNULL); isNull && fieldMeta.OmitEmpty {
		return nil, true, nil
	}

	return av, false, nil
}

func (q *Query) marshalFieldSourceValue(fieldMeta *model.FieldMetadata, fieldValue reflect.Value, now time.Time) (any, error) {
	valueToConvert := fieldValue.Interface()

	switch {
	case fieldMeta.IsUpdatedAt:
		return now, nil
	case fieldMeta.IsCreatedAt:
		// A managed creation time the model already carries is the item's
		// creation time; only a write that is the creation takes the clock.
		if existing, ok := valueToConvert.(time.Time); ok && !existing.IsZero() {
			return existing, nil
		}
		return now, nil
	case fieldMeta.IsVersion:
		if fieldValue.IsZero() {
			return int64(0), nil
		}
		return valueToConvert, nil
	case fieldMeta.IsTTL:
		return ttlUnixSecondsIfTime(fieldMeta.DBName, fieldValue, valueToConvert)
	case fieldcodec.HasJSONTag(fieldMeta.Tags):
		return fieldcodec.NormalizeJSONReflectValue(fieldMeta.Type, fieldValue)
	default:
		return valueToConvert, nil
	}
}

func ttlUnixSecondsIfTime(fieldName string, fieldValue reflect.Value, value any) (any, error) {
	if fieldValue.Type() != reflect.TypeOf(time.Time{}) || fieldValue.IsZero() {
		return value, nil
	}

	ttlTime, ok := value.(time.Time)
	if !ok {
		return nil, fmt.Errorf("expected time.Time for TTL field %s, got %T", fieldName, value)
	}
	return ttlTime.Unix(), nil
}

func (q *Query) marshalAttributeValue(fieldMeta *model.FieldMetadata, value any) (types.AttributeValue, error) {
	if fieldcodec.HasJSONTag(fieldMeta.Tags) {
		return expr.ConvertToAttributeValue(value)
	}
	if q.converter != nil {
		if fieldMeta.IsSet {
			return q.converter.ConvertToSet(value, true)
		}
		return q.converter.ToAttributeValue(value)
	}
	return expr.ConvertToAttributeValue(value)
}

func (q *Query) marshalItemTagged(item any) (map[string]types.AttributeValue, error) {
	modelValue := reflect.ValueOf(item)
	if !modelValue.IsValid() {
		return nil, fmt.Errorf("item must be a struct")
	}
	if modelValue.Kind() == reflect.Pointer {
		if modelValue.IsNil() {
			return nil, fmt.Errorf("item must be a struct")
		}
		modelValue = modelValue.Elem()
	}
	if modelValue.Kind() != reflect.Struct {
		return nil, fmt.Errorf("item must be a struct")
	}

	if q.usesFlatAnonymousEmbedEncoding() {
		return q.marshalItemTaggedFlat(modelValue)
	}

	modelType := modelValue.Type()
	out := make(map[string]types.AttributeValue)

	// Legacy tag-driven helper marshaling intentionally preserves anonymous
	// embedded struct container writes (for example `BaseObject: {...}`) rather
	// than flattening promoted fields. Focused regressions fence that shape.
	for i := 0; i < modelType.NumField(); i++ {
		field := modelType.Field(i)
		if !field.IsExported() {
			continue
		}

		tag := field.Tag.Get("theorydb")
		if tag == "-" {
			continue
		}

		fieldValue := modelValue.Field(i)
		if !fieldValue.IsValid() {
			continue
		}

		if fieldcodec.HasModifier(tag, "omitempty") && reflectutil.IsEmpty(fieldValue) {
			continue
		}

		av, err := q.marshalTaggedFieldAttributeValue(field, fieldValue)
		if err != nil {
			return nil, err
		}

		out[field.Name] = av
	}

	return out, nil
}

// applyTimestampsFromItem records in the model exactly the lifecycle values the
// write is about to store, by reading them back out of the item it just
// marshaled.
//
// Reading the marshaled item rather than taking a second clock sample is what
// makes a managed creation time stable: the value the caller now holds is
// byte-for-byte the value that was stored, so writing that model again preserves
// it instead of moving it by however long the two clock reads were apart.
func (q *Query) applyTimestampsFromItem(item map[string]types.AttributeValue) {
	modelValue, ok := q.lifecycleModelValue(item)
	if !ok {
		return
	}

	for _, fieldMeta := range q.rawMetadata.Fields {
		if fieldMeta == nil || (!fieldMeta.IsCreatedAt && !fieldMeta.IsUpdatedAt) {
			continue
		}

		field := modelValue.FieldByIndex(fieldMeta.IndexPath)
		if !field.CanSet() || field.Type() != reflect.TypeOf(time.Time{}) {
			continue
		}
		if stored, ok := lifecycleTimeInItem(item, fieldMeta.DBName); ok {
			field.Set(reflect.ValueOf(stored))
		}
	}
}

// lifecycleModelValue reports the settable struct a write populated, and false
// for the cases where recording the stored timestamps is not possible.
func (q *Query) lifecycleModelValue(item map[string]types.AttributeValue) (reflect.Value, bool) {
	if q == nil || q.rawMetadata == nil || q.model == nil || len(item) == 0 {
		return reflect.Value{}, false
	}

	modelValue := reflect.ValueOf(q.model)
	if modelValue.Kind() != reflect.Pointer || modelValue.IsNil() {
		return reflect.Value{}, false
	}
	modelValue = modelValue.Elem()
	if modelValue.Kind() != reflect.Struct {
		return reflect.Value{}, false
	}
	return modelValue, true
}

// lifecycleTimeInItem reads one stored lifecycle timestamp back out of a
// marshaled item.
func lifecycleTimeInItem(item map[string]types.AttributeValue, dbName string) (time.Time, bool) {
	stored, ok := item[dbName].(*types.AttributeValueMemberS)
	if !ok {
		return time.Time{}, false
	}
	parsed, err := time.Parse(time.RFC3339Nano, stored.Value)
	if err != nil {
		return time.Time{}, false
	}
	return parsed, true
}

// OrFilter adds an OR filter condition
