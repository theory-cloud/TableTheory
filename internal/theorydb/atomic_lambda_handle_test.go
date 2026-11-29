package theorydb

import (
	"context"
	"sync"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// atomicHandleRecord is the model the handle tests below count on. It is a
// plain single-table shape: one partition, one sort key, two numeric
// attributes.
type atomicHandleRecord struct {
	PK      string `theorydb:"pk,attr:PK" json:"PK"`
	SK      string `theorydb:"sk,attr:SK" json:"SK"`
	Counter int64  `theorydb:"attr:counter,omitempty" json:"counter,omitempty"`
	Floor   int64  `theorydb:"attr:floor,omitempty" json:"floor,omitempty"`
}

func (atomicHandleRecord) TableName() string { return "atomic_handle_records" }

// TestLambdaInitHandleServesIncrementAndAdvance pins the handle a Lambda
// function actually holds.
//
// The reported failure: a product that builds its database with LambdaInit
// calls tabletheory.Increment on that handle and gets "database of type
// *theorydb.LambdaDB does not implement core.AtomicCounter" before any request
// is built, while the same call on the wrapped DB works. LambdaDB embeds
// core.ExtendedDB, so the promoted method set stopped at the embedded interface;
// the primitives have to be declared on the handle.
func TestLambdaInitHandleServesIncrementAndAdvance(t *testing.T) {
	t.Run("increment", func(t *testing.T) {
		httpClient := newCapturingHTTPClient(map[string]string{
			"DynamoDB_20120810.UpdateItem": `{"Attributes":{"counter":{"N":"7"}}}`,
		})
		stubSessionConfigLoad(t, func(context.Context, ...func(*config.LoadOptions) error) (aws.Config, error) {
			return minimalAWSConfig(httpClient), nil
		})
		resetGlobalLambdaDB(t)

		ldb, err := LambdaInit(&atomicHandleRecord{})
		require.NoError(t, err)

		// The cold-start handle is the one a product passes to the helper.
		handle, ok := any(ldb).(core.AtomicCounter)
		require.True(t, ok, "LambdaInit handle %T must satisfy core.AtomicCounter", ldb)

		next, err := handle.Increment(context.Background(), &atomicHandleRecord{PK: "TENANT#1", SK: "STATE"}, "counter", 1)
		require.NoError(t, err)
		assert.Equal(t, int64(7), next)
		assert.Contains(t, capturedTargets(httpClient), "DynamoDB_20120810.UpdateItem")
	})

	t.Run("advance", func(t *testing.T) {
		httpClient := newCapturingHTTPClient(map[string]string{
			"DynamoDB_20120810.UpdateItem": `{"Attributes":{"floor":{"N":"10"}}}`,
		})
		stubSessionConfigLoad(t, func(context.Context, ...func(*config.LoadOptions) error) (aws.Config, error) {
			return minimalAWSConfig(httpClient), nil
		})
		resetGlobalLambdaDB(t)

		ldb, err := LambdaInit(&atomicHandleRecord{})
		require.NoError(t, err)

		handle, ok := any(ldb).(core.AtomicCounter)
		require.True(t, ok, "LambdaInit handle %T must satisfy core.AtomicCounter", ldb)

		floor, err := handle.Advance(context.Background(), &atomicHandleRecord{PK: "TENANT#1", SK: "STATE"}, "floor", 10)
		require.NoError(t, err)
		assert.True(t, floor.Advanced)
		assert.Equal(t, int64(10), floor.Value)
		assert.Contains(t, capturedTargets(httpClient), "DynamoDB_20120810.UpdateItem")
	})
}

// TestLambdaTimeoutHandleServesIncrementAndAdvance covers the second standard
// handle: the core.DB that LambdaDB.WithLambdaTimeout derives for one
// invocation. It must serve both primitives, and the writes must land on the
// same table and client as every other operation on that handle.
func TestLambdaTimeoutHandleServesIncrementAndAdvance(t *testing.T) {
	fake := fakedb.New()
	db, err := NewWithClient(session.Config{Region: "us-east-1"}, fake)
	require.NoError(t, err)

	concrete, ok := db.(*DB)
	require.True(t, ok)
	ldb := &LambdaDB{ExtendedDB: db, db: concrete, modelCache: &sync.Map{}}

	ctx, cancel := context.WithDeadline(context.Background(), time.Now().Add(30*time.Second))
	t.Cleanup(cancel)

	invocationDB := ldb.WithLambdaTimeout(ctx)
	counter, ok := invocationDB.(core.AtomicCounter)
	require.True(t, ok, "the WithLambdaTimeout handle %T must satisfy core.AtomicCounter", invocationDB)

	item := &atomicHandleRecord{PK: "TENANT#1", SK: "STATE"}
	first, err := counter.Increment(ctx, item, "counter", 3)
	require.NoError(t, err)
	assert.Equal(t, int64(3), first)

	second, err := counter.Increment(ctx, item, "counter", 4)
	require.NoError(t, err)
	assert.Equal(t, int64(7), second)

	advanced, err := counter.Advance(ctx, item, "floor", 100)
	require.NoError(t, err)
	assert.True(t, advanced.Advanced)
	assert.Equal(t, int64(100), advanced.Value)

	// A smaller proposal is a no-op that reports the held value.
	held, err := counter.Advance(ctx, item, "floor", 50)
	require.NoError(t, err)
	assert.False(t, held.Advanced)
	assert.Equal(t, int64(100), held.Value)

	// The writes landed durably on the same table the handle reads.
	stored := fake.Items("atomic_handle_records")
	require.Len(t, stored, 1)
	counterValue, ok := stored[0]["counter"].(*types.AttributeValueMemberN)
	require.True(t, ok)
	assert.Equal(t, "7", counterValue.Value)
	floorValue, ok := stored[0]["floor"].(*types.AttributeValueMemberN)
	require.True(t, ok)
	assert.Equal(t, "100", floorValue.Value)
}

// TestLambdaDBWithoutDBReportsUninitialized pins the failure mode of a handle
// that was never initialized: an error, never a panic.
func TestLambdaDBWithoutDBReportsUninitialized(t *testing.T) {
	// The assertions below are reached through the interface on purpose: the
	// handle has to satisfy core.AtomicCounter even when it was never
	// initialized, and the failure has to be an error rather than a panic.
	//
	// "db only" covers the handle shape with an unfinished embedding: it still
	// forwards to the DB it carries instead of reporting uninitialized.
	dbOnly, err := NewWithClient(session.Config{Region: "us-east-1"}, fakedb.New())
	require.NoError(t, err)
	concrete, ok := dbOnly.(*DB)
	require.True(t, ok)

	handles := map[string]*LambdaDB{
		"typed nil": nil,
		"zero":      {},
		"db only":   {db: concrete, modelCache: &sync.Map{}},
	}
	for name, handle := range handles {
		t.Run(name, func(t *testing.T) {
			counter, ok := any(handle).(core.AtomicCounter)
			require.True(t, ok, "handle %T must satisfy core.AtomicCounter", handle)

			_, err := counter.Increment(context.Background(), &atomicHandleRecord{PK: "P", SK: "S"}, "counter", 1)
			if name == "db only" {
				require.NoError(t, err)
				_, err = counter.Advance(context.Background(), &atomicHandleRecord{PK: "P", SK: "S"}, "floor", 1)
				require.NoError(t, err)
				return
			}
			require.Error(t, err)
			_, err = counter.Advance(context.Background(), &atomicHandleRecord{PK: "P", SK: "S"}, "floor", 1)
			require.Error(t, err)
		})
	}
}
