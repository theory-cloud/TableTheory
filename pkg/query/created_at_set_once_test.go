package query_test

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"gopkg.in/yaml.v3"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// Managed created_at is set exactly once per item. Every test in this file
// writes the *same item* through a different write path with a value that
// carries no creation time, and asserts the stored creation time never moves.
//
// The facts these journeys assert are the shared ones in
// contract-tests/serialization/lifecycle-timestamps.yml, so Go, TypeScript and
// Python are pinned to the same statements rather than to three local ones.
//
// The values the tests write stand for the journeys a caller actually reaches:
// a modified copy, a rebuild from a literal, a retried batch flush and a
// transactional put. None of them carries the stored creation time, so none of
// them can be the mechanism that preserves it — the write is.

// setOnOnceItem is the opted-in model shape these journeys use.
//
//nolint:govet // Field order mirrors the production model shape.
type setOnOnceItem struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Nickname  string    `theorydb:"attr:nickname,omitempty" json:"nickname,omitempty"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
}

func (setOnOnceItem) TableName() string { return "created_at_set_once" }

// uncreatedCopy builds a value for the same item that carries no creation time,
// which is what a modified copy, a rebuild from a literal or a retried flush all
// look like to the writer.
func uncreatedCopy(nickname string) *setOnOnceItem {
	return &setOnOnceItem{PK: "SET#ONCE", SK: "STATE", Nickname: nickname}
}

func storedCreatedAt(t *testing.T, fake *fakedb.Fake) types.AttributeValue {
	t.Helper()
	items := fake.Items("created_at_set_once")
	require.Len(t, items, 1, "the fake must have stored exactly one item")
	return items[0]["createdAt"]
}

func storedUpdatedAt(t *testing.T, fake *fakedb.Fake) types.AttributeValue {
	t.Helper()
	items := fake.Items("created_at_set_once")
	require.Len(t, items, 1, "the fake must have stored exactly one item")
	return items[0]["updatedAt"]
}

// TestCreatedAtSetOnce_PutModifiedCopyBatchAndTransaction walks the journey a
// caller reaches without ever reading the item back: a put, a put of a modified
// copy, a batch write and a transactional put of the same item.
//
// The creation time must not move on any of them, and the update time must
// advance on every one of them.
func TestCreatedAtSetOnce_PutModifiedCopyBatchAndTransaction(t *testing.T) {
	clock := &advancingClock{stamps: []time.Time{
		time.Date(2026, 1, 2, 3, 4, 5, 1, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 6, 2, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 7, 3, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 8, 4, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 9, 5, time.UTC),
	}}
	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: clock.Now}, fake)
	require.NoError(t, err)

	// The creating write.
	require.NoError(t, db.Model(uncreatedCopy("v0")).CreateOrUpdate())
	createdAt := storedCreatedAt(t, fake)
	updatedAt := storedUpdatedAt(t, fake)

	// 1. A modified copy that carries no creation time.
	require.NoError(t, db.Model(uncreatedCopy("v1")).CreateOrUpdate())
	assert.Equal(t, createdAt, storedCreatedAt(t, fake),
		"a modified copy must not restamp the item's creation time")
	assert.NotEqual(t, updatedAt, storedUpdatedAt(t, fake),
		"the update time must advance on every write")
	updatedAt = storedUpdatedAt(t, fake)

	// 2. The same value again through the batch write path.
	require.NoError(t, db.Model(uncreatedCopy("v2")).BatchWrite([]any{uncreatedCopy("v2")}, nil))
	assert.Equal(t, createdAt, storedCreatedAt(t, fake),
		"a batch write must not restamp the item's creation time")
	assert.NotEqual(t, updatedAt, storedUpdatedAt(t, fake),
		"a batch write must advance the update time")
	updatedAt = storedUpdatedAt(t, fake)

	// 3. The same item again through the transactional put path.
	require.NoError(t, db.Transact().Put(uncreatedCopy("v3")).Execute())
	assert.Equal(t, createdAt, storedCreatedAt(t, fake),
		"a transactional put must not restamp the item's creation time")
	assert.NotEqual(t, updatedAt, storedUpdatedAt(t, fake),
		"a transactional put must advance the update time")
}

// TestCreatedAtSetOnce_SameValueReplayedThroughEveryPutPath replays one held
// model value through each put path — a retried batch flush, a retried
// transaction, a repeated put — and asserts the stored creation time is the one
// the first write stored.
func TestCreatedAtSetOnce_SameValueReplayedThroughEveryPutPath(t *testing.T) {
	clock := &advancingClock{stamps: []time.Time{
		time.Date(2026, 1, 2, 3, 4, 5, 1, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 6, 2, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 7, 3, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 8, 4, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 9, 5, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 10, 6, time.UTC),
	}}
	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: clock.Now}, fake)
	require.NoError(t, err)

	held := uncreatedCopy("held")
	require.NoError(t, db.Model(held).CreateOrUpdate())
	createdAt := storedCreatedAt(t, fake)

	// The same held value replayed through the batch write path twice, which is
	// a retried or periodic batch flush.
	require.NoError(t, db.Model(held).BatchWrite([]any{held}, nil))
	assert.Equal(t, createdAt, storedCreatedAt(t, fake), "batch write replay")
	require.NoError(t, db.Model(held).BatchWrite([]any{held}, nil))
	assert.Equal(t, createdAt, storedCreatedAt(t, fake), "second batch write replay")

	// The same held value replayed through the batch create path.
	require.NoError(t, db.Model(held).BatchCreate([]any{held}))
	assert.Equal(t, createdAt, storedCreatedAt(t, fake), "batch create replay")

	// The same held value replayed through the transactional put path, twice.
	require.NoError(t, db.Transact().Put(held).Execute())
	assert.Equal(t, createdAt, storedCreatedAt(t, fake), "transactional put replay")
	require.NoError(t, db.Transact().Put(held).Execute())
	assert.Equal(t, createdAt, storedCreatedAt(t, fake), "second transactional put replay")

	// And through a single put again, for the path the rule started on.
	require.NoError(t, db.Model(held).CreateOrUpdate())
	assert.Equal(t, createdAt, storedCreatedAt(t, fake), "single put replay")
}

// TestCreatedAtSetOnce_StoredValueWinsOverAFabricatedOne proves the resolution
// reads the item rather than trusting the caller for a write that carries no
// creation time.
func TestCreatedAtSetOnce_CreatingWriteKeepsTheValueTheModelSupplies(t *testing.T) {
	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fake)
	require.NoError(t, err)

	supplied := time.Date(2020, 5, 6, 7, 8, 9, 101112131, time.UTC)
	value := uncreatedCopy("supplied")
	value.CreatedAt = supplied
	require.NoError(t, db.Model(value).CreateOrUpdate())

	stored, ok := storedCreatedAt(t, fake).(*types.AttributeValueMemberS)
	require.True(t, ok)
	assert.Equal(t, supplied.Format(time.RFC3339Nano), stored.Value,
		"a value that supplies its own creation time is stored verbatim")
}

// TestSharedLifecycleTimestampsTableGoColumnUncreatedCopy asserts the Go column
// of the shared contract facts that pin this rule, through the same journey the
// two tests above walk.
func TestSharedLifecycleTimestampsTableGoColumnUncreatedCopy(t *testing.T) {
	raw, err := os.ReadFile(filepath.FromSlash(lifecycleTimestampsPath))
	require.NoError(t, err)

	var fixture lifecycleTimestampsFixture
	require.NoError(t, yaml.Unmarshal(raw, &fixture))

	want := func(fact string) string {
		t.Helper()
		column, ok := fixture.Facts[fact]
		require.True(t, ok, "the shared table must declare fact %q", fact)
		value, ok := column["go"]
		require.True(t, ok, "fact %q declares no go expectation", fact)
		return value
	}

	// The journey takes more clock reads than the fixture's three stamps, so it
	// extends the sequence rather than clamping: an update time that never moved
	// must fail, not pass because the clock ran out.
	clock := &advancingClock{stamps: append(
		lifecycleTimestampsClock(t, fixture).stamps,
		time.Date(2026, 1, 2, 3, 4, 8, 4, time.UTC),
		time.Date(2026, 1, 2, 3, 4, 9, 5, time.UTC),
	)}
	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: clock.Now}, fake)
	require.NoError(t, err)

	require.NoError(t, db.Model(uncreatedCopy("v0")).CreateOrUpdate())
	creation := storedCreatedAt(t, fake)

	assert.Equal(t, want("created_at_after_uncreated_copy_put"),
		lifecycleTimestampsToken(creation, "", fixture.Stamps),
		"the creating write stores the first stamp")

	beforeCopy := stampText(t, storedUpdatedAt(t, fake))
	require.NoError(t, db.Model(uncreatedCopy("v1")).CreateOrUpdate())
	assert.Equal(t, want("created_at_after_uncreated_copy_put"),
		lifecycleTimestampsToken(storedCreatedAt(t, fake), "", fixture.Stamps),
		"a modified copy keeps the stored creation time")
	assert.NotEqual(t, beforeCopy, stampText(t, storedUpdatedAt(t, fake)),
		"a modified copy advances the update time")

	beforeBatch := stampText(t, storedUpdatedAt(t, fake))
	require.NoError(t, db.Model(uncreatedCopy("v2")).BatchWrite([]any{uncreatedCopy("v2")}, nil))
	assert.Equal(t, want("created_at_after_uncreated_copy_batch_write"),
		lifecycleTimestampsToken(storedCreatedAt(t, fake), "", fixture.Stamps),
		"a batch write keeps the stored creation time")
	assert.NotEqual(t, beforeBatch, stampText(t, storedUpdatedAt(t, fake)),
		"a batch write advances the update time")

	beforeTransaction := stampText(t, storedUpdatedAt(t, fake))
	require.NoError(t, db.Transact().Put(uncreatedCopy("v3")).Execute())
	assert.Equal(t, want("created_at_after_uncreated_copy_transactional_put"),
		lifecycleTimestampsToken(storedCreatedAt(t, fake), "", fixture.Stamps),
		"a transactional put keeps the stored creation time")
	assert.NotEqual(t, beforeTransaction, stampText(t, storedUpdatedAt(t, fake)),
		"a transactional put advances the update time")
}

func stampText(t *testing.T, av types.AttributeValue) string {
	t.Helper()
	stored, ok := av.(*types.AttributeValueMemberS)
	if !ok {
		return ""
	}
	return stored.Value
}
