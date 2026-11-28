package query

import (
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
	"github.com/theory-cloud/tabletheory/v7/pkg/model"
)

// The resolution a managed put performs before it writes: reading the creation
// time the item already stores, and the cases where it must not read at all.

// createdResolutionItem opts in to the managed creation time.
//
//nolint:govet // Field order mirrors the production model shape.
type createdResolutionItem struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
}

func (createdResolutionItem) TableName() string { return "created_resolution" }

// unmanagedResolutionItem never opted in, so the runtime must not resolve
// anything for it.
//
//nolint:govet // Field order mirrors the production model shape.
type unmanagedResolutionItem struct {
	PK   string `theorydb:"pk,attr:PK" json:"PK"`
	Name string `theorydb:"attr:name,omitempty" json:"name,omitempty"`
}

func (unmanagedResolutionItem) TableName() string { return "created_resolution_owned" }

type resolutionMetadata struct {
	metadata *model.Metadata
}

func (m resolutionMetadata) RawMetadata() *model.Metadata { return m.metadata }
func (m resolutionMetadata) TableName() string            { return m.metadata.TableName }
func (m resolutionMetadata) VersionFieldName() string     { return "" }
func (m resolutionMetadata) Indexes() []core.IndexSchema  { return nil }
func (m resolutionMetadata) AttributeMetadata(string) *core.AttributeMetadata {
	return nil
}

func (m resolutionMetadata) PrimaryKey() core.KeySchema {
	schema := core.KeySchema{PartitionKey: m.metadata.PrimaryKey.PartitionKey.Name}
	if m.metadata.PrimaryKey.SortKey != nil {
		schema.SortKey = m.metadata.PrimaryKey.SortKey.Name
	}
	return schema
}

// resolutionExecutor answers the one read the resolution makes, and records it.
type resolutionExecutor struct {
	err      error
	stored   map[string]types.AttributeValue
	input    *core.CompiledQuery
	usedKey  map[string]types.AttributeValue
	queryErr error
	calls    int
}

func (e *resolutionExecutor) ExecuteQuery(*core.CompiledQuery, any) error { return e.queryErr }
func (e *resolutionExecutor) ExecuteScan(*core.CompiledQuery, any) error  { return e.queryErr }

func (e *resolutionExecutor) ExecuteGetItem(input *core.CompiledQuery, key map[string]types.AttributeValue, dest any) error {
	e.calls++
	e.input = input
	e.usedKey = key
	if e.err != nil {
		return e.err
	}
	raw, ok := dest.(*map[string]types.AttributeValue)
	if !ok {
		return fmt.Errorf("unexpected destination %T", dest)
	}
	*raw = e.stored
	return nil
}

func resolutionQuery(t *testing.T, modelValue any, executor QueryExecutor) *Query {
	t.Helper()
	metadata, err := model2registry(t).GetMetadata(modelValue)
	require.NoError(t, err)
	return New(modelValue, resolutionMetadata{metadata: metadata}, executor)
}

func model2registry(t *testing.T) *model.Registry {
	t.Helper()
	registry := model.NewRegistry()
	require.NoError(t, registry.Register(&createdResolutionItem{}))
	require.NoError(t, registry.Register(&unmanagedResolutionItem{}))
	return registry
}

func TestResolveStoredCreatedAtReadsTheStoredValueForAValueThatCarriesNone(t *testing.T) {
	exec := &resolutionExecutor{stored: map[string]types.AttributeValue{
		"createdAt": &types.AttributeValueMemberS{Value: "2026-01-02T03:04:05.000000001Z"},
	}}
	q := resolutionQuery(t, &createdResolutionItem{}, exec)
	item := map[string]types.AttributeValue{
		"PK":        &types.AttributeValueMemberS{Value: "SET#ONCE"},
		"SK":        &types.AttributeValueMemberS{Value: "STATE"},
		"createdAt": &types.AttributeValueMemberS{Value: "2026-02-02T00:00:00Z"},
	}

	require.NoError(t, q.resolveStoredCreatedAt(&createdResolutionItem{PK: "SET#ONCE", SK: "STATE"}, item))

	require.Equal(t, 1, exec.calls, "a value that carries no creation time must ask the item")
	stored, ok := item["createdAt"].(*types.AttributeValueMemberS)
	require.True(t, ok)
	assert.Equal(t, "2026-01-02T03:04:05.000000001Z", stored.Value,
		"the stored creation time wins over the one this write would have stamped")
	assert.Equal(t, "#created_at", exec.input.ProjectionExpression)
	assert.Equal(t, map[string]string{"#created_at": "createdAt"}, exec.input.ExpressionAttributeNames)
	require.NotNil(t, exec.input.ConsistentRead)
	assert.True(t, *exec.input.ConsistentRead, "the read must see the previous write")
	assert.Equal(t, map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "SET#ONCE"},
		"SK": &types.AttributeValueMemberS{Value: "STATE"},
	}, exec.usedKey)
}

func TestResolveStoredCreatedAtKeepsACarriedValueWithoutReading(t *testing.T) {
	exec := &resolutionExecutor{}
	q := resolutionQuery(t, &createdResolutionItem{}, exec)
	carried := time.Date(2020, 5, 6, 7, 8, 9, 101112131, time.UTC)
	item := map[string]types.AttributeValue{
		"PK":        &types.AttributeValueMemberS{Value: "SET#ONCE"},
		"SK":        &types.AttributeValueMemberS{Value: "STATE"},
		"createdAt": &types.AttributeValueMemberS{Value: carried.Format(time.RFC3339Nano)},
	}

	require.NoError(t, q.resolveStoredCreatedAt(&createdResolutionItem{
		PK: "SET#ONCE", SK: "STATE", CreatedAt: carried,
	}, item))

	assert.Equal(t, 0, exec.calls, "a value that supplies a creation time must not be read for")
	stored, ok := item["createdAt"].(*types.AttributeValueMemberS)
	require.True(t, ok)
	assert.Equal(t, carried.Format(time.RFC3339Nano), stored.Value)
}

func TestResolveStoredCreatedAtSkipsModelsThatDidNotOptIn(t *testing.T) {
	exec := &resolutionExecutor{}
	q := resolutionQuery(t, &unmanagedResolutionItem{}, exec)
	item := map[string]types.AttributeValue{"PK": &types.AttributeValueMemberS{Value: "A"}}

	require.NoError(t, q.resolveStoredCreatedAt(&unmanagedResolutionItem{PK: "A"}, item))
	assert.Equal(t, 0, exec.calls)
	assert.Len(t, item, 1, "an unmanaged model must not gain a lifecycle attribute")
}

func TestResolveStoredCreatedAtTreatsAnAbsentItemAsTheCreation(t *testing.T) {
	for name, execErr := range map[string]error{
		"item not found": theorydbErrors.ErrItemNotFound,
		"missing table":  &types.ResourceNotFoundException{},
	} {
		t.Run(name, func(t *testing.T) {
			exec := &resolutionExecutor{err: execErr}
			q := resolutionQuery(t, &createdResolutionItem{}, exec)
			item := map[string]types.AttributeValue{
				"PK": &types.AttributeValueMemberS{Value: "SET#ONCE"},
				"SK": &types.AttributeValueMemberS{Value: "STATE"},
			}

			require.NoError(t, q.resolveStoredCreatedAt(&createdResolutionItem{PK: "SET#ONCE", SK: "STATE"}, item),
				"a write the item does not answer for is the creation")
			_, hasCreatedAt := item["createdAt"]
			assert.False(t, hasCreatedAt)
		})
	}
}

func TestResolveStoredCreatedAtFailsClosedWhenTheStoredValueCannotBeRead(t *testing.T) {
	exec := &resolutionExecutor{err: errors.New("throttled")}
	q := resolutionQuery(t, &createdResolutionItem{}, exec)
	item := map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "SET#ONCE"},
		"SK": &types.AttributeValueMemberS{Value: "STATE"},
	}

	err := q.resolveStoredCreatedAt(&createdResolutionItem{PK: "SET#ONCE", SK: "STATE"}, item)
	require.Error(t, err, "guessing would move the item's creation time")
	assert.Contains(t, err.Error(), "failed to resolve the stored creation time")
}

func TestResolveStoredCreatedAtWithoutTheKeyIsANoOp(t *testing.T) {
	exec := &resolutionExecutor{}
	q := resolutionQuery(t, &createdResolutionItem{}, exec)
	item := map[string]types.AttributeValue{"SK": &types.AttributeValueMemberS{Value: "STATE"}}

	require.NoError(t, q.resolveStoredCreatedAt(&createdResolutionItem{SK: "STATE"}, item))
	assert.Equal(t, 0, exec.calls, "a write without its key cannot ask the item")
}

func TestResolveStoredCreatedAtWithoutAReaderKeepsTheOldBehavior(t *testing.T) {
	q := resolutionQuery(t, &createdResolutionItem{}, &legacyExecutor{})
	item := map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "SET#ONCE"},
		"SK": &types.AttributeValueMemberS{Value: "STATE"},
	}
	require.NoError(t, q.resolveStoredCreatedAt(&createdResolutionItem{PK: "SET#ONCE", SK: "STATE"}, item))
}

// legacyExecutor is a query executor with no GetItem support.
type legacyExecutor struct{}

func (e *legacyExecutor) ExecuteQuery(*core.CompiledQuery, any) error { return nil }
func (e *legacyExecutor) ExecuteScan(*core.CompiledQuery, any) error  { return nil }

func TestRecordStoredTimestampsWritesWhatTheWriteStored(t *testing.T) {
	exec := &resolutionExecutor{}
	q := resolutionQuery(t, &createdResolutionItem{}, exec)
	value := &createdResolutionItem{PK: "SET#ONCE", SK: "STATE"}
	item := map[string]types.AttributeValue{
		"createdAt": &types.AttributeValueMemberS{Value: "2026-01-02T03:04:05.000000001Z"},
		"updatedAt": &types.AttributeValueMemberS{Value: "not a timestamp"},
	}

	q.recordStoredTimestamps(value, item)

	assert.Equal(t, "2026-01-02T03:04:05.000000001Z", value.CreatedAt.Format(time.RFC3339Nano))
}

func TestRecordStoredTimestampsIgnoresValuesItCannotSet(t *testing.T) {
	exec := &resolutionExecutor{}
	q := resolutionQuery(t, &createdResolutionItem{}, exec)
	item := map[string]types.AttributeValue{
		"createdAt": &types.AttributeValueMemberS{Value: "2026-01-02T03:04:05.000000001Z"},
	}

	// A non-pointer model, a nil pointer, a non-struct and an empty item are all
	// shapes with nothing to write; none may panic.
	q.recordStoredTimestamps(createdResolutionItem{}, item)
	q.recordStoredTimestamps((*createdResolutionItem)(nil), item)
	q.recordStoredTimestamps(42, item)
	q.recordStoredTimestamps(&createdResolutionItem{}, map[string]types.AttributeValue{})
	q.recordStoredTimestamps(&createdResolutionItem{}, map[string]types.AttributeValue{
		"createdAt": &types.AttributeValueMemberN{Value: "1"},
	})
}

func TestCarriedCreatedAtReadsOnlyATimeField(t *testing.T) {
	metadata, err := model2registry(t).GetMetadata(&createdResolutionItem{})
	require.NoError(t, err)

	_, ok := carriedCreatedAt(nil, metadata.CreatedAtField.IndexPath)
	assert.False(t, ok, "a nil model carries nothing")

	_, ok = carriedCreatedAt((*createdResolutionItem)(nil), metadata.CreatedAtField.IndexPath)
	assert.False(t, ok, "a nil pointer carries nothing")

	_, ok = carriedCreatedAt(struct{}{}, metadata.CreatedAtField.IndexPath)
	assert.False(t, ok, "a struct without the field carries nothing")

	carried, ok := carriedCreatedAt(&createdResolutionItem{}, metadata.CreatedAtField.IndexPath)
	assert.True(t, ok)
	assert.True(t, carried.IsZero())
}

func TestPrimaryKeyFromItemRejectsItemsWithoutTheirKey(t *testing.T) {
	exec := &resolutionExecutor{}
	q := resolutionQuery(t, &createdResolutionItem{}, exec)

	_, ok := q.primaryKeyFromItem(map[string]types.AttributeValue{"PK": &types.AttributeValueMemberS{Value: "A"}})
	assert.False(t, ok, "a composite-key item without its sort key has no key")

	key, ok := q.primaryKeyFromItem(map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "A"},
		"SK": &types.AttributeValueMemberS{Value: "S"},
	})
	require.True(t, ok)
	assert.Len(t, key, 2)
}

// Compile-time guard: the executor above is the interface the resolution relies
// on, so a change to it fails here rather than at runtime.
var _ GetItemExecutor = (*resolutionExecutor)(nil)
