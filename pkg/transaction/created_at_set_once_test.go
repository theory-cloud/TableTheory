package transaction_test

import (
	"context"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// The transactional put owns the managed lifecycle attributes it writes: a
// transactional put is a put, so it sets an item's creation time once and
// advances its update time, exactly like the single-put paths.
//
// These are the transactional half of the shared contract in
// contract-tests/serialization/lifecycle-timestamps.yml.

// transactedLifecycleRecord is the opted-in model these journeys write.
//
//nolint:govet // Field order mirrors the production model shape.
type transactedLifecycleRecord struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Value     string    `theorydb:"attr:value,omitempty" json:"value,omitempty"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
}

func (transactedLifecycleRecord) TableName() string { return "transacted_lifecycle_record" }

func transactedClock() func() time.Time {
	stamps := []time.Time{
		time.Date(2026, 1, 2, 3, 4, 5, 1, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 6, 2, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 7, 3, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 8, 4, time.UTC),
	}
	calls := 0
	return func() time.Time {
		value := stamps[len(stamps)-1]
		if calls < len(stamps) {
			value = stamps[calls]
		}
		calls++
		return value
	}
}

func storedTransacted(t *testing.T, fake *fakedb.Fake) map[string]types.AttributeValue {
	t.Helper()
	items := fake.Items("transacted_lifecycle_record")
	require.Len(t, items, 1, "the fake must have stored exactly one item")
	return items[0]
}

func storedString(t *testing.T, item map[string]types.AttributeValue, attribute string) string {
	t.Helper()
	value, ok := item[attribute].(*types.AttributeValueMemberS)
	require.True(t, ok, "%s must be stored as a string", attribute)
	return value.Value
}

func TestTransactionalPutSetsTheCreationTimeOnce(t *testing.T) {
	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: transactedClock()}, fake)
	require.NoError(t, err)
	ctx := context.Background()

	// The first transactional put is the creation: both managed attributes come
	// from the one clock read the write makes.
	require.NoError(t, db.Transact().WithContext(ctx).Put(&transactedLifecycleRecord{
		PK: "SET#ONCE", SK: "STATE", Value: "v0",
	}).Execute())
	first := storedTransacted(t, fake)
	require.NotNil(t, first["createdAt"])

	// A second transactional put carries no creation time and keeps the stored
	// one: the transaction resolved it from the item before it wrote.
	require.NoError(t, db.Transact().WithContext(ctx).Put(&transactedLifecycleRecord{
		PK: "SET#ONCE", SK: "STATE", Value: "v1",
	}).Execute())
	second := storedTransacted(t, fake)

	assert.Equal(t, first["createdAt"], second["createdAt"],
		"a transactional put must keep the stored creation time")
	assert.NotEqual(t, first["updatedAt"], second["updatedAt"],
		"a transactional put must advance the update time")
}

func TestTransactionalPutKeepsACreationTimeTheModelCarries(t *testing.T) {
	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: transactedClock()}, fake)
	require.NoError(t, err)

	carried := time.Date(2020, 5, 6, 7, 8, 9, 101112131, time.UTC)
	require.NoError(t, db.Transact().Put(&transactedLifecycleRecord{
		PK: "SET#CARRIED", SK: "STATE", CreatedAt: carried,
	}).Execute())

	assert.Equal(t, carried.Format(time.RFC3339Nano),
		storedString(t, storedTransacted(t, fake), "createdAt"),
		"a value that supplies its own creation time is stored verbatim")
}

func TestTransactionalCreateIsTheCreation(t *testing.T) {
	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: transactedClock()}, fake)
	require.NoError(t, err)

	require.NoError(t, db.Transact().Create(&transactedLifecycleRecord{
		PK: "SET#CREATE", SK: "STATE",
	}).Execute())

	created := storedString(t, storedTransacted(t, fake), "createdAt")
	assert.NotEmpty(t, created)
	assert.NotEqual(t, "0001-01-01T00:00:00Z", created,
		"the transactional create must stamp a creation time rather than the model's zero value")
}
