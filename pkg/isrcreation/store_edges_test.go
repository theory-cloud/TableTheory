package isrcreation_test

import (
	"context"
	"errors"
	"io"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/isrcreation"
)

func TestSnapshotPresenceHelpers(t *testing.T) {
	empty := isrcreation.Snapshot{}
	assert.False(t, empty.BudgetPresent())
	assert.False(t, empty.EntryPresent())

	full := isrcreation.Snapshot{Budget: budget(0, 1), Entry: freshEntry(10)}
	assert.True(t, full.BudgetPresent())
	assert.True(t, full.EntryPresent())
}

func TestErrorIsIgnoresUnrelatedTargets(t *testing.T) {
	assert.False(t, errors.Is(isrcreation.ErrLeaseHeld, io.EOF))
	assert.False(t, isrcreation.ErrLeaseHeld.Is(nil))
}

func TestKeyDerivationPropagatesScopeErrors(t *testing.T) {
	invalid := isrcreation.Scope{}
	_, err := invalid.BudgetPartitionKey()
	require.Error(t, err)
	_, _, err = isrcreation.EntryKey(invalid, "/cache")
	require.Error(t, err)

	valid := testScope()
	_, _, err = isrcreation.EntryKey(valid, "")
	require.Error(t, err)
}

func TestStoreErrorsAreReported(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)
	h.fake.Reset()

	_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.Error(t, err)

	_, err = h.store.Budget(ctx)
	require.Error(t, err)

	_, _, err = h.store.Get(ctx, "/a", 0)
	require.Error(t, err)

	require.Error(t, h.store.EnsureScope(ctx, 0))
	require.Error(t, h.store.Release(ctx, isrcreation.ReleaseInput{CacheKey: "/a", OwnerID: "worker-a", LeaseToken: "t"}))
	_, err = h.store.ReapExpired(ctx, 0, 5)
	require.Error(t, err)

	err = h.store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          "/a",
		OwnerID:           "worker-a",
		LeaseToken:        "t",
		HTMLPointer:       "s3://bucket/a.html",
		GeneratedAtUnix:   1,
		RevalidateSeconds: 30,
	})
	require.Error(t, err)
}

func TestReapReclaimsExpiredLeases(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 4, func(cfg *isrcreation.Config) { cfg.LeaseDurationSeconds = 10 })

	for _, key := range []string{"/a", "/b", "/c"} {
		_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: key, OwnerID: "worker-a"})
		require.NoError(t, err)
	}
	require.Equal(t, int64(3), h.requireBudget(t).ActiveEntries)

	h.setClock(h.clock() + 11)
	first, err := h.store.ReapExpired(ctx, 0, 2)
	require.NoError(t, err)
	assert.Equal(t, 2, first.Reaped, "the reap batch is bounded by the requested limit")
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries)

	second, err := h.store.ReapExpired(ctx, 0, 2)
	require.NoError(t, err)
	assert.Equal(t, 1, second.Reaped)
	assert.Equal(t, int64(0), h.requireBudget(t).ActiveEntries)
	assert.Len(t, h.items(), 1, "only the budget row is left")
}

func TestReapSkipsRowsThatAreStillLive(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 4, func(cfg *isrcreation.Config) { cfg.LeaseDurationSeconds = 100 })

	_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)

	// The row is live, so the query does not even offer it as a candidate.
	reaped, err := h.store.ReapExpired(ctx, 0, 5)
	require.NoError(t, err)
	assert.Equal(t, isrcreation.ReapResult{}, reaped)
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries)
}

func TestDefaultTokenGeneratorMintsDistinctTokens(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 4, func(cfg *isrcreation.Config) { cfg.Token = nil })

	first, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)
	second, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/b", OwnerID: "worker-a"})
	require.NoError(t, err)

	assert.NotEmpty(t, first.LeaseToken)
	assert.NotEmpty(t, second.LeaseToken)
	assert.NotEqual(t, first.LeaseToken, second.LeaseToken)
}
