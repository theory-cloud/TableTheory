package theorydb_test

import (
	"context"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
	"github.com/theory-cloud/tabletheory/v7/pkg/model"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// atomicGuardedItem owns every attribute a counter must never rewrite, so the
// refusals can be asserted one by one.
//
//nolint:govet // Field order mirrors the production model shape.
type atomicGuardedItem struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Counter   int64     `theorydb:"attr:counter,omitempty" json:"counter,omitempty"`
	Version   int64     `theorydb:"version,attr:version" json:"version"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
	TTL       int64     `theorydb:"ttl,attr:ttl,omitempty" json:"ttl,omitempty"`
	Secret    string    `theorydb:"attr:secret,omitempty,encrypted" json:"secret,omitempty"`
	Tags      []string  `theorydb:"attr:tags,omitempty,set" json:"tags,omitempty"`
	Label     string    `theorydb:"attr:label,omitempty" json:"label,omitempty"`
	Float     float64   `theorydb:"attr:float,omitempty" json:"float,omitempty"`
}

func (atomicGuardedItem) TableName() string { return "atomic_guarded" }

// atomicSingleKeyItem has no sort key, so the single-key key-extraction path is
// exercised too.
type atomicSingleKeyItem struct {
	PK      string `theorydb:"pk,attr:PK" json:"PK"`
	Counter int64  `theorydb:"attr:counter,omitempty" json:"counter,omitempty"`
}

func (atomicSingleKeyItem) TableName() string { return "atomic_single_key" }

// singleKeyCounter declares a table whose only key is the partition key, because
// the built-in fake otherwise assumes a PK/SK table.
func singleKeyCounter(t *testing.T) core.AtomicCounter {
	t.Helper()
	fake := fakedb.New()
	_, err := fake.CreateTable(context.Background(), &dynamodb.CreateTableInput{
		TableName: aws.String("atomic_single_key"),
		AttributeDefinitions: []types.AttributeDefinition{
			{AttributeName: aws.String("PK"), AttributeType: types.ScalarAttributeTypeS},
		},
		KeySchema: []types.KeySchemaElement{
			{AttributeName: aws.String("PK"), KeyType: types.KeyTypeHash},
		},
	})
	require.NoError(t, err)

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fake)
	require.NoError(t, err)

	counter, ok := db.(core.AtomicCounter)
	require.True(t, ok)
	return counter
}

func guardedCounter(t *testing.T) core.AtomicCounter {
	t.Helper()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fakedb.New())
	require.NoError(t, err)

	counter, ok := db.(core.AtomicCounter)
	require.True(t, ok)
	return counter
}

func TestAtomicPrimitives_RefuseAttributeRoles(t *testing.T) {
	ctx := context.Background()
	counter := guardedCounter(t)
	item := &atomicGuardedItem{PK: "ROLE", SK: "STATE"}

	refused := map[string]string{
		"PK":        "part of the primary key",
		"SK":        "part of the primary key",
		"version":   "optimistic-lock version",
		"createdAt": "managed lifecycle timestamp",
		"updatedAt": "managed lifecycle timestamp",
		"ttl":       "TTL attribute",
		"secret":    "encrypted field",
	}

	for attribute, reason := range refused {
		_, err := counter.Increment(ctx, item, attribute, 1)
		require.Error(t, err, "increment must refuse %s", attribute)
		assert.Contains(t, err.Error(), reason, "increment refusal for %s", attribute)

		_, err = counter.Advance(ctx, item, attribute, 1)
		require.Error(t, err, "advance must refuse %s", attribute)
		assert.Contains(t, err.Error(), reason, "advance refusal for %s", attribute)
	}
}

func TestAtomicPrimitives_RefuseNonNumericAndUnknownAttributes(t *testing.T) {
	ctx := context.Background()
	counter := guardedCounter(t)
	item := &atomicGuardedItem{PK: "SHAPE", SK: "STATE"}

	// A string and a set are not numbers, so neither ADD nor the ordering
	// comparison is defined on them.
	for _, attribute := range []string{"label", "tags"} {
		_, err := counter.Increment(ctx, item, attribute, 1)
		require.Error(t, err, "increment must refuse %s", attribute)
		assert.Contains(t, err.Error(), "must be a numeric attribute")
	}

	// A numeric attribute is accepted, including a float.
	for _, attribute := range []string{"counter", "float"} {
		_, err := counter.Increment(ctx, item, attribute, 1)
		require.NoError(t, err, "increment must accept %s", attribute)
	}

	// By Go field name and by DynamoDB attribute name both resolve.
	_, err := counter.Increment(ctx, item, "Counter", 1)
	require.NoError(t, err, "the Go field name must resolve")
	_, err = counter.Increment(ctx, item, "noSuchAttribute", 1)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "unknown attribute")
}

func TestAtomicPrimitives_RefuseUnaddressableItems(t *testing.T) {
	ctx := context.Background()
	counter := guardedCounter(t)

	_, err := counter.Increment(ctx, nil, "counter", 1)
	require.Error(t, err, "a nil model must be refused")

	_, err = counter.Increment(ctx, (*atomicGuardedItem)(nil), "counter", 1)
	require.Error(t, err, "a nil model pointer must be refused")

	_, err = counter.Increment(ctx, "not a model", "counter", 1)
	require.Error(t, err, "a non-struct model must be refused")

	_, err = counter.Increment(ctx, &atomicGuardedItem{SK: "STATE"}, "counter", 1)
	require.Error(t, err, "an empty partition key must be refused")
	assert.Contains(t, err.Error(), "empty")

	_, err = counter.Increment(ctx, &atomicGuardedItem{PK: "KEY"}, "counter", 1)
	require.Error(t, err, "an empty sort key must be refused")
}

func TestAtomicPrimitives_SingleKeyModel(t *testing.T) {
	ctx := context.Background()
	counter := singleKeyCounter(t)

	item := &atomicSingleKeyItem{PK: "SINGLE"}
	first, err := counter.Increment(ctx, item, "counter", 5)
	require.NoError(t, err)
	assert.Equal(t, int64(5), first)

	moved, err := counter.Advance(ctx, item, "counter", 9)
	require.NoError(t, err)
	assert.True(t, moved.Advanced)
	assert.Equal(t, int64(9), moved.Value)
}

func TestAtomicPrimitives_AdvanceFromAbsentItemReportsAndCreates(t *testing.T) {
	ctx := context.Background()
	counter := guardedCounter(t)

	// The item does not exist at all: the condition passes on an absent
	// attribute and the advance creates the item with the attribute alone.
	result, err := counter.Advance(ctx, &atomicGuardedItem{PK: "ABSENT", SK: "STATE"}, "counter", 42)
	require.NoError(t, err)
	assert.True(t, result.Advanced)
	assert.Equal(t, int64(42), result.Value)
}

func TestAtomicPrimitives_NilContextUsesTheDatabaseContext(t *testing.T) {
	counter := guardedCounter(t)

	//nolint:staticcheck // a nil context is the documented fallback path.
	value, err := counter.Increment(nil, &atomicGuardedItem{PK: "CTX", SK: "STATE"}, "counter", 1)
	require.NoError(t, err)
	assert.Equal(t, int64(1), value)
}

// TestAtomicPrimitives_NonIntegerStoredValueIsReported pins the read side of a
// no-op: an attribute holding something that is not an integer is reported rather
// than silently truncated to one, because a counter that has been corrupted into
// 1.5 must not become 1.
func TestAtomicPrimitives_NonIntegerStoredValueIsReported(t *testing.T) {
	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fake)
	require.NoError(t, err)

	counter, ok := db.(core.AtomicCounter)
	require.True(t, ok)

	require.NoError(t, fake.Seed("atomic_guarded", map[string]types.AttributeValue{
		"PK":      &types.AttributeValueMemberS{Value: "CORRUPT"},
		"SK":      &types.AttributeValueMemberS{Value: "STATE"},
		"counter": &types.AttributeValueMemberN{Value: "1.5"},
	}))

	// 1.5 is not less than 1, so the write is a no-op and the held value is
	// reported. Reporting it means parsing it, and a non-integer is an error.
	_, err = counter.Advance(context.Background(), &atomicGuardedItem{PK: "CORRUPT", SK: "STATE"}, "counter", 1)
	require.Error(t, err, "a non-integer where a counter is expected must be reported")
	assert.Contains(t, err.Error(), "not an integer")
}

func TestAtomicPrimitives_NilDatabaseAndUnsupportedDatabase(t *testing.T) {
	var db *tabletheory.DB
	_, err := db.Increment(context.Background(), &atomicGuardedItem{PK: "NIL"}, "counter", 1)
	require.Error(t, err, "a nil database must be refused")

	// The package-level entry points report a database that does not implement
	// the additive interface instead of panicking.
	_, err = tabletheory.Increment(context.Background(), nil, &atomicGuardedItem{PK: "NIL"}, "counter", 1)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "core.AtomicCounter")

	_, err = tabletheory.Advance(context.Background(), nil, &atomicGuardedItem{PK: "NIL"}, "counter", 1)
	require.Error(t, err)
	assert.Contains(t, err.Error(), "core.AtomicCounter")
}

func TestAtomicPrimitives_PackageHelpersMatchTheInterface(t *testing.T) {
	ctx := context.Background()
	fake := fakedb.New()
	_, err := fake.CreateTable(context.Background(), &dynamodb.CreateTableInput{
		TableName: aws.String("atomic_single_key"),
		AttributeDefinitions: []types.AttributeDefinition{
			{AttributeName: aws.String("PK"), AttributeType: types.ScalarAttributeTypeS},
		},
		KeySchema: []types.KeySchemaElement{
			{AttributeName: aws.String("PK"), KeyType: types.KeyTypeHash},
		},
	})
	require.NoError(t, err)

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fake)
	require.NoError(t, err)

	item := &atomicSingleKeyItem{PK: "HELPERS"}
	next, err := tabletheory.Increment(ctx, db, item, "counter", 2)
	require.NoError(t, err)
	assert.Equal(t, int64(2), next)

	floor, err := tabletheory.Advance(ctx, db, item, "counter", 2)
	require.NoError(t, err)
	assert.False(t, floor.Advanced, "an equal value is not an advance")
	assert.Equal(t, int64(2), floor.Value)

	advanced, err := tabletheory.Advance(ctx, db, item, "counter", 3)
	require.NoError(t, err)
	assert.True(t, advanced.Advanced)
	assert.Equal(t, int64(3), advanced.Value)
}

// atomicWriteOnceItem declares the model-level mutation policy the generic
// query, transaction and batch writers already enforce.
//
//nolint:govet // Field order mirrors the production model shape.
type atomicWriteOnceItem struct {
	PK      string `theorydb:"pk,attr:PK" json:"PK"`
	SK      string `theorydb:"sk,attr:SK" json:"SK"`
	Counter int64  `theorydb:"attr:counter,omitempty" json:"counter,omitempty"`
}

func (atomicWriteOnceItem) TableName() string { return "atomic_write_once" }

func (atomicWriteOnceItem) WritePolicy() model.WritePolicy {
	return model.WritePolicy{Mode: model.WritePolicyModeWriteOnce}
}

// atomicProtectedItem declares one protected attribute that must never change
// through a generic mutation.
//
//nolint:govet // Field order mirrors the production model shape.
type atomicProtectedItem struct {
	PK         string `theorydb:"pk,attr:PK" json:"PK"`
	SK         string `theorydb:"sk,attr:SK" json:"SK"`
	Counter    int64  `theorydb:"attr:counter,omitempty" json:"counter,omitempty"`
	FloorValue int64  `theorydb:"attr:pinnedFloor,omitempty" json:"pinnedFloor,omitempty"`
}

func (atomicProtectedItem) TableName() string { return "atomic_protected" }

func (atomicProtectedItem) WritePolicy() model.WritePolicy {
	return model.WritePolicy{
		Mode:                model.WritePolicyModeMutable,
		ProtectedAttributes: []string{"pinnedFloor"},
	}
}

// Scan row 10 (commit:dc672aff): the atomic primitives are generic high-level
// write APIs, so a model that declares `write_once` — or protects one attribute
// — must not be mutable through Increment or Advance. They were the only generic
// write path that never read the policy, so the narrowest possible bypass of a
// declared policy was a counter increment.
func TestReproROW10AtomicPrimitivesHonourTheModelWritePolicy(t *testing.T) {
	ctx := context.Background()
	counter := guardedCounter(t)

	writeOnce := &atomicWriteOnceItem{PK: "WO", SK: "STATE"}
	_, err := counter.Increment(ctx, writeOnce, "counter", 1)
	require.ErrorIs(t, err, theorydbErrors.ErrImmutableModelMutation,
		"increment must refuse a write_once model")
	_, err = counter.Advance(ctx, writeOnce, "counter", 1)
	require.ErrorIs(t, err, theorydbErrors.ErrImmutableModelMutation,
		"advance must refuse a write_once model")

	protected := &atomicProtectedItem{PK: "PROTECTED", SK: "STATE"}
	_, err = counter.Increment(ctx, protected, "pinnedFloor", 1)
	require.ErrorIs(t, err, theorydbErrors.ErrProtectedFieldMutation,
		"increment must refuse a protected attribute")
	_, err = counter.Advance(ctx, protected, "pinnedFloor", 1)
	require.ErrorIs(t, err, theorydbErrors.ErrProtectedFieldMutation,
		"advance must refuse a protected attribute")

	// The ordinary control: an unprotected counter on the same model still
	// increments, so the refusal is scoped to the declared policy.
	value, err := counter.Increment(ctx, protected, "counter", 1)
	require.NoError(t, err, "an unprotected counter must still increment")
	assert.Equal(t, int64(1), value)
}
