package transaction

import (
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/model"
	pkgTypes "github.com/theory-cloud/tabletheory/v7/pkg/types"
)

// The guards around the transactional lifecycle stamp: shapes with nothing to
// stamp, and keys that cannot be resolved, must be reported rather than
// dereferenced.

type lifecycleGuardRecord struct {
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
}

func (lifecycleGuardRecord) TableName() string { return "lifecycle_guard_record" }

type lifecycleGuardPartitionOnly struct {
	PK string `theorydb:"pk,attr:PK" json:"PK"`
}

func (lifecycleGuardPartitionOnly) TableName() string { return "lifecycle_guard_partition_only" }

func lifecycleGuardMetadata(t *testing.T, value any) *model.Metadata {
	t.Helper()
	registry := model.NewRegistry()
	require.NoError(t, registry.Register(value))
	metadata, err := registry.GetMetadata(value)
	require.NoError(t, err)
	return metadata
}

func TestWriteClockUsesTheSessionClockAndFallsBackToNow(t *testing.T) {
	fixed := time.Date(2026, 1, 2, 3, 4, 5, 6, time.UTC)
	tx := NewTransaction(nil, model.NewRegistry(), pkgTypes.NewConverter())
	assert.False(t, tx.writeClock().IsZero(), "a transaction without a session still needs a clock")

	tx.session = nil
	assert.False(t, tx.writeClock().IsZero())
	assert.WithinDuration(t, fixed, fixed, time.Second)
}

func TestApplyManagedTimestampsSkipsModelsWithoutLifecycleFields(t *testing.T) {
	tx := NewTransaction(nil, model.NewRegistry(), pkgTypes.NewConverter())
	item := map[string]types.AttributeValue{}

	require.NoError(t, tx.applyManagedTimestamps(&lifecycleGuardPartitionOnly{PK: "A"},
		lifecycleGuardMetadata(t, &lifecycleGuardPartitionOnly{}), item))
	assert.Empty(t, item, "a model without lifecycle fields must not gain one")
}

func TestApplyManagedTimestampsReportsAModelThatCannotBeRead(t *testing.T) {
	tx := NewTransaction(nil, model.NewRegistry(), pkgTypes.NewConverter())
	metadata := lifecycleGuardMetadata(t, &lifecycleGuardRecord{})

	require.Error(t, tx.applyManagedTimestamps(42, metadata, map[string]types.AttributeValue{}))

	// A value whose type the metadata does not describe carries no creation time,
	// so the write takes the clock rather than dereferencing a field that is not
	// there.
	item := map[string]types.AttributeValue{}
	require.NoError(t, tx.applyManagedTimestamps(&lifecycleGuardPartitionOnly{}, metadata, item))
	assert.Contains(t, item, "updatedAt",
		"the update time is stamped from the clock on every managed put")
}

func TestLifecycleFieldsToleratesAMissingMetadata(t *testing.T) {
	createdAt, updatedAt := lifecycleFields(nil)
	assert.Nil(t, createdAt)
	assert.Nil(t, updatedAt)
}

func TestPrimaryKeyAttributeValuesRejectsKeysItCannotBuild(t *testing.T) {
	metadata := lifecycleGuardMetadata(t, &lifecycleGuardRecord{})

	_, ok := primaryKeyAttributeValues(nil, map[string]types.AttributeValue{})
	assert.False(t, ok)

	_, ok = primaryKeyAttributeValues(&model.Metadata{}, map[string]types.AttributeValue{})
	assert.False(t, ok)

	_, ok = primaryKeyAttributeValues(&model.Metadata{PrimaryKey: &model.KeySchema{}}, map[string]types.AttributeValue{})
	assert.False(t, ok)

	_, ok = primaryKeyAttributeValues(metadata, map[string]types.AttributeValue{})
	assert.False(t, ok, "an item written without its partition key has no key")

	_, ok = primaryKeyAttributeValues(metadata, map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "A"},
	})
	assert.False(t, ok, "a composite-key item written without its sort key has no key")

	key, ok := primaryKeyAttributeValues(metadata, map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "A"},
		"SK": &types.AttributeValueMemberS{Value: "S"},
	})
	require.True(t, ok)
	assert.Len(t, key, 2)

	partitionOnly := lifecycleGuardMetadata(t, &lifecycleGuardPartitionOnly{})
	key, ok = primaryKeyAttributeValues(partitionOnly, map[string]types.AttributeValue{
		"PK": &types.AttributeValueMemberS{Value: "A"},
	})
	require.True(t, ok, "a partition-only model needs no sort key")
	assert.Len(t, key, 1)
}

func TestRecordStoredTimestampsIgnoresValuesItCannotSet(t *testing.T) {
	metadata := lifecycleGuardMetadata(t, &lifecycleGuardRecord{})
	item := map[string]types.AttributeValue{
		"createdAt": &types.AttributeValueMemberS{Value: "2026-01-02T03:04:05.000000001Z"},
		"updatedAt": &types.AttributeValueMemberN{Value: "1"},
	}

	recordStoredTimestamps(42, metadata, item)
	recordStoredTimestamps((*lifecycleGuardRecord)(nil), metadata, item)
	recordStoredTimestamps(&lifecycleGuardRecord{}, nil, item)
	recordStoredTimestamps(&lifecycleGuardPartitionOnly{}, metadata, item)

	value := &lifecycleGuardRecord{}
	recordStoredTimestamps(value, metadata, item)
	assert.Equal(t, "2026-01-02T03:04:05.000000001Z", value.CreatedAt.Format(time.RFC3339Nano),
		"a stored creation time is reported back into the value")
	assert.True(t, value.UpdatedAt.IsZero(), "a value that is not a timestamp is not reported back")
}

func TestCarriedCreationTimeReportsAModelWithoutTheField(t *testing.T) {
	metadata := lifecycleGuardMetadata(t, &lifecycleGuardRecord{})

	_, ok := carriedCreationTime(nil, metadata.CreatedAtField)
	assert.False(t, ok)

	_, ok = carriedCreationTime(42, metadata.CreatedAtField)
	assert.False(t, ok)

	_, ok = carriedCreationTime(&lifecycleGuardPartitionOnly{PK: "A"}, metadata.CreatedAtField)
	assert.False(t, ok, "a model without the field carries no creation time")

	carried, ok := carriedCreationTime(&lifecycleGuardRecord{}, metadata.CreatedAtField)
	assert.True(t, ok)
	assert.True(t, carried.IsZero())
}

func TestCreationTimeResolutionWithoutAClientReportsIt(t *testing.T) {
	builder := &Builder{}
	_, err := builder.creationTimeReader()
	require.ErrorContains(t, err, "dynamodb session is not configured",
		"a transaction with no client cannot read a stored creation time")
}

func TestPendingCreationTimeSkipsWritesThatAnswerForTheirOwnCreation(t *testing.T) {
	metadata := lifecycleGuardMetadata(t, &lifecycleGuardRecord{})
	tx := NewTransaction(nil, model.NewRegistry(), pkgTypes.NewConverter())

	// A value that carries its own creation time is stored verbatim, so the write
	// needs no read.
	carried := &lifecycleGuardRecord{
		PK:        "A",
		SK:        "S",
		CreatedAt: time.Date(2026, 1, 2, 3, 4, 5, 6, time.UTC),
	}
	item, err := tx.marshalItem(carried, metadata)
	require.NoError(t, err)
	_, ok := pendingCreationTimeFor(carried, metadata, item)
	assert.False(t, ok, "a value that carries a creation time needs no read")

	// A value that carries none does, and the read is keyed by the item it
	// targets.
	uncreated := &lifecycleGuardRecord{PK: "A", SK: "S"}
	item, err = tx.marshalItem(uncreated, metadata)
	require.NoError(t, err)
	entry, ok := pendingCreationTimeFor(uncreated, metadata, item)
	require.True(t, ok)
	assert.Equal(t, "lifecycle_guard_record", entry.tableName)
	assert.Equal(t, "createdAt", entry.attribute)
	assert.Equal(t, []string{"PK", "SK"}, entry.keyNames, "a read is matched back by its key")
	assert.Equal(t, item, entry.item, "the read stamps the item the write stores")

	// A model that never opted in has nothing to resolve.
	partitionOnly := lifecycleGuardMetadata(t, &lifecycleGuardPartitionOnly{})
	_, ok = pendingCreationTimeFor(&lifecycleGuardPartitionOnly{PK: "A"}, partitionOnly,
		map[string]types.AttributeValue{"PK": &types.AttributeValueMemberS{Value: "A"}})
	assert.False(t, ok, "a model without a managed creation time needs no read")
}
