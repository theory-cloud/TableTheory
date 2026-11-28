package marshal

import (
	"reflect"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
)

// createdTimestampValue renders the managed created-at attribute for one write.
//
// The write clock stamps the attribute only when the model does not already
// carry a creation time. A later write therefore never restamps an item it did
// not create: the value the caller holds survives the put verbatim. That is the
// whole difference between a managed timestamp and a rewritten column — before
// this rule the runtime told every caller what its creation time was, every
// time, and a model that owned a column called CreatedAt lost its data.
//
// A zero value means "this write is the creation", so the clock supplies the
// stamp. created_at is written once because the runtime records what it wrote
// back into the model, and every subsequent write of that model carries it.
func createdTimestampValue(fieldValue reflect.Value, nowStr string) types.AttributeValue {
	if existing, ok := existingCreatedAt(fieldValue); ok {
		return &types.AttributeValueMemberS{Value: existing.Format(time.RFC3339Nano)}
	}
	return &types.AttributeValueMemberS{Value: nowStr}
}

// existingCreatedAt reports the creation time a model already carries. Model
// validation restricts managed lifecycle fields to time.Time, so anything else
// is not a managed timestamp and is reported as absent rather than guessed at.
func existingCreatedAt(fieldValue reflect.Value) (time.Time, bool) {
	if !fieldValue.IsValid() || fieldValue.Type() != timeType {
		return time.Time{}, false
	}
	existing, ok := fieldValue.Interface().(time.Time)
	if !ok || existing.IsZero() {
		return time.Time{}, false
	}
	return existing, true
}
