package integration

import (
	"context"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
)

// CreatedAtSetOnceItem is an opted-in model written through every put path.
//
//nolint:govet // Field order mirrors the production model shape.
type CreatedAtSetOnceItem struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Nickname  string    `theorydb:"attr:nickname,omitempty" json:"nickname,omitempty"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
}

func (CreatedAtSetOnceItem) TableName() string { return "CreatedAtSetOnceItems" }

// TestCreatedAtSetOnceAcrossWritePaths proves the rule against a real DynamoDB:
// a managed creation time is set once per item, whatever value the write is
// given. The values written here carry no creation time, which is what a
// modified copy, a rebuild from a literal, a retried batch and a transactional
// put all look like to the writer.
func TestCreatedAtSetOnceAcrossWritePaths(t *testing.T) {
	testCtx := InitTestDB(t)
	ctx := context.Background()
	testCtx.CreateTableIfNotExists(t, &CreatedAtSetOnceItem{})

	uncreated := func(nickname string) *CreatedAtSetOnceItem {
		return &CreatedAtSetOnceItem{PK: "SET#ONCE", SK: "STATE", Nickname: nickname}
	}
	load := func() CreatedAtSetOnceItem {
		t.Helper()
		var stored CreatedAtSetOnceItem
		require.NoError(t, testCtx.DB.Model(&CreatedAtSetOnceItem{}).
			WithContext(ctx).
			Where("PK", "=", "SET#ONCE").
			Where("SK", "=", "STATE").
			First(&stored))
		return stored
	}

	require.NoError(t, testCtx.DB.Model(uncreated("v0")).WithContext(ctx).CreateOrUpdate())
	createdAt := load().CreatedAt
	updatedAt := load().UpdatedAt
	require.False(t, createdAt.IsZero(), "the creating write must store a creation time")

	// 1. A modified copy that carries no creation time.
	require.NoError(t, testCtx.DB.Model(uncreated("v1")).WithContext(ctx).CreateOrUpdate())
	assert.Equal(t, createdAt, load().CreatedAt, "a modified copy must not restamp")
	assert.True(t, load().UpdatedAt.After(updatedAt), "the update time must advance")
	updatedAt = load().UpdatedAt

	// 2. A batch write of the same item.
	require.NoError(t, testCtx.DB.Model(uncreated("v2")).WithContext(ctx).BatchWrite([]any{uncreated("v2")}, nil))
	assert.Equal(t, createdAt, load().CreatedAt, "a batch write must not restamp")
	assert.True(t, load().UpdatedAt.After(updatedAt), "a batch write must advance the update time")
	updatedAt = load().UpdatedAt

	// 3. A batch create of the same item.
	require.NoError(t, testCtx.DB.Model(uncreated("v3")).WithContext(ctx).BatchCreate([]any{uncreated("v3")}))
	assert.Equal(t, createdAt, load().CreatedAt, "a batch create must not restamp")
	assert.True(t, load().UpdatedAt.After(updatedAt), "a batch create must advance the update time")
	updatedAt = load().UpdatedAt

	// 4. A transactional put of the same item, twice: a retried transaction.
	require.NoError(t, testCtx.DB.Transact().WithContext(ctx).Put(uncreated("v4")).Execute())
	assert.Equal(t, createdAt, load().CreatedAt, "a transactional put must not restamp")
	assert.True(t, load().UpdatedAt.After(updatedAt), "a transactional put must advance the update time")
	updatedAt = load().UpdatedAt
	require.NoError(t, testCtx.DB.Transact().WithContext(ctx).Put(uncreated("v5")).Execute())
	assert.Equal(t, createdAt, load().CreatedAt, "a repeated transactional put must not restamp")
	assert.True(t, load().UpdatedAt.After(updatedAt), "a repeated transactional put must advance the update time")

	// 5. And a single put again, for the path the rule started on.
	require.NoError(t, testCtx.DB.Model(uncreated("v6")).WithContext(ctx).CreateOrUpdate())
	assert.Equal(t, createdAt, load().CreatedAt, "a repeated put must not restamp")
}

// TestCreatedAtSetOnceSameValueReplayBatchProof replays one held value through a
// real BatchWriteItem twice, which is a retried or periodic batch flush.
func TestCreatedAtSetOnceSameValueReplayBatchProof(t *testing.T) {
	testCtx := InitTestDB(t)
	ctx := context.Background()
	testCtx.CreateTableIfNotExists(t, &CreatedAtSetOnceItem{})

	held := &CreatedAtSetOnceItem{PK: "SET#REPLAY", SK: "STATE", Nickname: "held"}
	require.NoError(t, testCtx.DB.Model(held).WithContext(ctx).BatchWrite([]any{held}, nil))

	var first CreatedAtSetOnceItem
	require.NoError(t, testCtx.DB.Model(&CreatedAtSetOnceItem{}).
		WithContext(ctx).
		Where("PK", "=", "SET#REPLAY").
		Where("SK", "=", "STATE").
		First(&first))
	require.False(t, first.CreatedAt.IsZero())

	require.NoError(t, testCtx.DB.Model(held).WithContext(ctx).BatchWrite([]any{held}, nil))

	var second CreatedAtSetOnceItem
	require.NoError(t, testCtx.DB.Model(&CreatedAtSetOnceItem{}).
		WithContext(ctx).
		Where("PK", "=", "SET#REPLAY").
		Where("SK", "=", "STATE").
		First(&second))
	assert.Equal(t, first.CreatedAt, second.CreatedAt,
		"a replayed batch write must keep the stored creation time")
}
