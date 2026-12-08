package isrcreation_test

import (
	"context"
	"errors"
	"strconv"
	"sync"
	"testing"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
	"github.com/theory-cloud/tabletheory/v7/pkg/isrcreation"
)

func TestOpenValidatesConfiguration(t *testing.T) {
	h := newHarness(t, 3)
	cases := map[string]struct {
		models isrcreation.Models
		db     isrcreation.DB
		code   string
		cfg    isrcreation.Config
	}{
		"no db": {
			models: testModels(),
			cfg:    isrcreation.Config{Scope: testScope(), CapacityLimit: 3},
			code:   isrcreation.CodeInvalidRequest,
		},
		"no models": {
			db:   h.db,
			cfg:  isrcreation.Config{Scope: testScope(), CapacityLimit: 3},
			code: isrcreation.CodeInvalidRequest,
		},
		"incomplete models": {
			db:     h.db,
			models: isrcreation.Models{NewBudget: testModels().NewBudget},
			cfg:    isrcreation.Config{Scope: testScope(), CapacityLimit: 3},
			code:   isrcreation.CodeInvalidRequest,
		},
		"empty scope": {
			db:     h.db,
			models: testModels(),
			cfg:    isrcreation.Config{CapacityLimit: 3},
			code:   isrcreation.CodeInvalidRequest,
		},
		"no capacity": {
			db:     h.db,
			models: testModels(),
			cfg:    isrcreation.Config{Scope: testScope()},
			code:   isrcreation.CodeInvalidRequest,
		},
		"negative window": {
			db:     h.db,
			models: testModels(),
			cfg:    isrcreation.Config{Scope: testScope(), CapacityLimit: 3, LeaseDurationSeconds: -1},
			code:   isrcreation.CodeInvalidRequest,
		},
	}
	for name, testCase := range cases {
		t.Run(name, func(t *testing.T) {
			_, err := isrcreation.Open(testCase.db, testCase.models, testCase.cfg)
			require.Error(t, err)
			assert.Equal(t, testCase.code, isrcreation.ErrorCode(err))
		})
	}

	opened, err := isrcreation.Open(h.db, testModels(), isrcreation.Config{Scope: testScope(), CapacityLimit: 3})
	require.NoError(t, err)
	assert.Equal(t, testScope(), opened.Scope())
	assert.Equal(t, int64(3), opened.CapacityLimit())
}

func TestEnsureScopeCreatesAndConverges(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 4)

	require.NoError(t, h.store.EnsureScope(ctx, 0))
	stored := h.requireBudget(t)
	assert.Equal(t, isrcreation.SchemaVersion, stored.SchemaVersion)
	assert.Equal(t, int64(4), stored.CapacityLimit)
	assert.Equal(t, int64(0), stored.ActiveEntries)

	// A second ensure is a no-op: the row is the scope's single budget.
	require.NoError(t, h.store.EnsureScope(ctx, 0))
	require.Len(t, h.items(), 1)

	// With no live entries the capacity converges (the documented migration step).
	converged, err := isrcreation.Open(h.db, testModels(), isrcreation.Config{
		Scope:         testScope(),
		CapacityLimit: 6,
		Now:           h.clock,
		Token:         h.nextToken,
	})
	require.NoError(t, err)
	require.NoError(t, converged.EnsureScope(ctx, 0))
	assert.Equal(t, int64(6), h.requireBudget(t).CapacityLimit)
}

func TestEnsureScopeRefusesAChangedCapacityWithLiveEntries(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 4)
	require.NoError(t, h.store.EnsureScope(ctx, 0))
	_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)

	raised, err := isrcreation.Open(h.db, testModels(), isrcreation.Config{
		Scope:         testScope(),
		CapacityLimit: 9,
		Now:           h.clock,
		Token:         h.nextToken,
	})
	require.NoError(t, err)
	err = raised.EnsureScope(ctx, 0)
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeCapacityConfigMismatch, isrcreation.ErrorCode(err))
	assert.Equal(t, int64(4), h.requireBudget(t).CapacityLimit, "a refused migration never rewrites the budget")
}

func TestAcquireAdmitsAndCounts(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)

	result, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)
	assert.True(t, result.Admitted)
	assert.Equal(t, isrcreation.KindAdmitNew, result.Kind)
	assert.Equal(t, int64(1), result.ActiveEntries)
	assert.NotEmpty(t, result.LeaseToken)
	assert.Equal(t, h.clock()+isrcreation.DefaultLeaseDurationSeconds, result.LeaseExpiresAt)

	result, err = h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/b", OwnerID: "worker-a"})
	require.NoError(t, err)
	assert.True(t, result.Admitted)
	assert.Equal(t, int64(2), result.ActiveEntries)
	assert.Equal(t, int64(2), h.requireBudget(t).ActiveEntries)
}

// repro_TT_ISR_CREATION/per_instance_cap_bypass: a bound that lives in one
// process admits every instance's copy of the limit. The model must refuse the
// third entry even though a fresh store instance asks for it.
func TestReproISRCreationPerInstanceCapBypass(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)

	// Two independent stores over the same table stand in for two fleet instances.
	second, err := isrcreation.Open(h.db, testModels(), isrcreation.Config{
		Scope:         testScope(),
		CapacityLimit: 2,
		Now:           h.clock,
		Token:         h.nextToken,
	})
	require.NoError(t, err)

	_, err = h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)
	_, err = second.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/b", OwnerID: "worker-b"})
	require.NoError(t, err)

	_, err = second.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/c", OwnerID: "worker-b"})
	require.Error(t, err, "a second instance must not get its own copy of the cap")
	assert.Equal(t, isrcreation.CodeCapacityExceeded, isrcreation.ErrorCode(err))
	assert.Equal(t, int64(2), h.requireBudget(t).ActiveEntries)
	assert.Len(t, h.items(), 3, "the budget plus exactly two counted entries")
}

// repro_TT_ISR_CREATION/cross_instance_contention: concurrent contenders across
// two stores admit exactly the capacity, never more.
func TestReproISRCreationCrossInstanceContention(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 3)

	second, err := isrcreation.Open(h.db, testModels(), isrcreation.Config{
		Scope:         testScope(),
		CapacityLimit: 3,
		Now:           h.clock,
		Token:         h.nextToken,
	})
	require.NoError(t, err)
	require.NoError(t, h.store.EnsureScope(ctx, 0))

	stores := []*isrcreation.Store{h.store, second}
	var waitGroup sync.WaitGroup
	results := make([]error, 8)
	for i := 0; i < 8; i++ {
		waitGroup.Add(1)
		go func(index int) {
			defer waitGroup.Done()
			store := stores[index%2]
			_, err := store.Acquire(ctx, isrcreation.AcquireInput{
				CacheKey: "/contended/" + strconv.Itoa(index),
				OwnerID:  "worker-" + strconv.Itoa(index),
			})
			results[index] = err
		}(i)
	}
	waitGroup.Wait()

	admitted := 0
	refused := 0
	for _, err := range results {
		switch {
		case err == nil:
			admitted++
		case isrcreation.ErrorCode(err) == isrcreation.CodeCapacityExceeded,
			isrcreation.ErrorCode(err) == isrcreation.CodeContended:
			refused++
		default:
			t.Fatalf("unexpected acquire error: %v", err)
		}
	}
	assert.Equal(t, 3, admitted, "exactly the configured capacity is admitted")
	assert.Equal(t, 5, refused)
	assert.Equal(t, int64(3), h.requireBudget(t).ActiveEntries)
}

// repro_TT_ISR_CREATION/duplicate_acquire: a retried acquire by the owner renews
// the same lease and never consumes a second slot.
func TestReproISRCreationDuplicateAcquire(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)

	first, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)
	h.setClock(h.clock() + 10)
	second, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)

	assert.True(t, second.Admitted)
	assert.Equal(t, isrcreation.KindRenew, second.Kind)
	assert.Equal(t, first.LeaseToken, second.LeaseToken, "a retry keeps its own token")
	assert.Equal(t, int64(1), second.ActiveEntries, "a retry never consumes a second slot")
	assert.Greater(t, second.LeaseExpiresAt, first.LeaseExpiresAt)
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries)
}

// repro_TT_ISR_CREATION/owner_mismatch: another owner can neither steal a live
// lease nor commit or release one it does not own.
func TestReproISRCreationOwnerMismatch(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)

	lease, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)

	_, err = h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-b"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeLeaseHeld, isrcreation.ErrorCode(err))

	err = h.store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          "/a",
		OwnerID:           "worker-b",
		LeaseToken:        lease.LeaseToken,
		HTMLPointer:       "s3://bucket/a.html",
		GeneratedAtUnix:   h.clock(),
		RevalidateSeconds: 60,
	})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeNotOwner, isrcreation.ErrorCode(err))

	err = h.store.Release(ctx, isrcreation.ReleaseInput{
		CacheKey:   "/a",
		OwnerID:    "worker-b",
		LeaseToken: lease.LeaseToken,
	})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeNotOwner, isrcreation.ErrorCode(err))
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries, "a refused release frees nothing")
}

// repro_TT_ISR_CREATION/expiry: an expired lease is taken over and an expired
// entry is reclaimed, while fresh content is never deleted.
func TestReproISRCreationExpiry(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2, func(cfg *isrcreation.Config) { cfg.LeaseDurationSeconds = 30 })

	lease, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)

	// Nothing is expired yet: the reaper reclaims nothing.
	reaped, err := h.store.ReapExpired(ctx, 0, 10)
	require.NoError(t, err)
	assert.Equal(t, isrcreation.ReapResult{}, reaped)

	// Past the lease window another owner takes the slot over in place.
	h.setClock(lease.LeaseExpiresAt + 1)
	takeover, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-b"})
	require.NoError(t, err)
	assert.Equal(t, isrcreation.KindAdmitTakeover, takeover.Kind)
	assert.NotEqual(t, lease.LeaseToken, takeover.LeaseToken)
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries, "a takeover reuses the counted slot")

	// A committed generation is not reclaimed before its freshness ends.
	require.NoError(t, h.store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          "/a",
		OwnerID:           "worker-b",
		LeaseToken:        takeover.LeaseToken,
		HTMLPointer:       "s3://bucket/a.html",
		GeneratedAtUnix:   h.clock(),
		RevalidateSeconds: 60,
	}))
	reaped, err = h.store.ReapExpired(ctx, 0, 10)
	require.NoError(t, err)
	assert.Equal(t, isrcreation.ReapResult{}, reaped, "a fresh entry is never reaped")

	// Once it stops being fresh the reaper frees the slot.
	h.setClock(h.clock() + 61)
	reaped, err = h.store.ReapExpired(ctx, 0, 10)
	require.NoError(t, err)
	assert.Equal(t, 1, reaped.Reaped)
	assert.Equal(t, int64(0), h.requireBudget(t).ActiveEntries)
	assert.Len(t, h.items(), 1, "only the budget row is left")
}

// repro_TT_ISR_CREATION/missing_fresh_entry_refusal: a miss with the budget full
// is the typed capacity refusal and performs no lease, commit or write.
func TestReproISRCreationMissingFreshEntryRefusal(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 1)

	lease, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)
	require.NoError(t, h.store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          "/a",
		OwnerID:           "worker-a",
		LeaseToken:        lease.LeaseToken,
		HTMLPointer:       "s3://bucket/a.html",
		GeneratedAtUnix:   h.clock(),
		RevalidateSeconds: 60,
	}))

	before := h.items()
	_, err = h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/b", OwnerID: "worker-b"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeCapacityExceeded, isrcreation.ErrorCode(err))

	after := h.items()
	assert.Len(t, after, len(before), "a capacity refusal writes nothing")
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries)

	// A stale entry is never served merely because it exists.
	h.setClock(h.clock() + 120)
	view, fresh, err := h.store.Get(ctx, "/a", 0)
	require.NoError(t, err)
	assert.False(t, fresh)
	assert.Equal(t, "s3://bucket/a.html", view.HTMLPointer)

	// Past the freshness window the same miss takes the entry over instead of
	// refusing: an expired entry does not need a new slot.
	result, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-c"})
	require.NoError(t, err)
	assert.Equal(t, isrcreation.KindAdmitTakeover, result.Kind)
}

// repro_TT_ISR_CREATION/fresh_shared_hit: a fresh entry is served through the
// refusal that carries it, with no lease and no write.
func TestReproISRCreationFreshSharedHitServesWithoutWriting(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)

	lease, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)
	require.NoError(t, h.store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          "/a",
		OwnerID:           "worker-a",
		LeaseToken:        lease.LeaseToken,
		HTMLPointer:       "s3://bucket/a.html",
		GeneratedAtUnix:   h.clock(),
		RevalidateSeconds: 60,
		ETag:              "\"etag-1\"",
		ContentType:       "text/html",
		StatusCode:        200,
	}))

	before := h.items()
	result, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-b"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeAlreadyFresh, isrcreation.ErrorCode(err))
	assert.False(t, result.Admitted)
	require.NotNil(t, result.Fresh)
	assert.Equal(t, "s3://bucket/a.html", result.Fresh.HTMLPointer)
	assert.Equal(t, "\"etag-1\"", result.Fresh.ETag)
	assert.Equal(t, int64(200), result.Fresh.StatusCode)
	assert.True(t, result.Fresh.Fresh(h.clock()), "a fresh hit is served from the same row")

	after := h.items()
	assert.Len(t, after, len(before), "a shared hit writes nothing")
}

func TestCommitIsIdempotentAndKeepsOneSlot(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)
	lease, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)

	commit := isrcreation.CommitInput{
		CacheKey:          "/a",
		OwnerID:           "worker-a",
		LeaseToken:        lease.LeaseToken,
		HTMLPointer:       "s3://bucket/a.html",
		GeneratedAtUnix:   h.clock(),
		RevalidateSeconds: 60,
	}
	require.NoError(t, h.store.Commit(ctx, commit))
	require.NoError(t, h.store.Commit(ctx, commit), "a retried commit is a success, not a second write")
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries)

	view, fresh, err := h.store.Get(ctx, "/a", 0)
	require.NoError(t, err)
	assert.True(t, fresh)
	assert.Equal(t, isrcreation.StateFresh, view.CreationState)
	assert.Empty(t, view.LeaseToken)

	// A different generation under the same token is not this lease's replay.
	other := commit
	other.HTMLPointer = "s3://bucket/b.html"
	err = h.store.Commit(ctx, other)
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeNotOwner, isrcreation.ErrorCode(err))
}

func TestCommitAfterExpiryIsRefused(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)
	lease, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)

	h.setClock(lease.LeaseExpiresAt + 1)
	err = h.store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          "/a",
		OwnerID:           "worker-a",
		LeaseToken:        lease.LeaseToken,
		HTMLPointer:       "s3://bucket/a.html",
		GeneratedAtUnix:   h.clock(),
		RevalidateSeconds: 60,
	})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeLeaseExpired, isrcreation.ErrorCode(err))
}

func TestCommitOnAnAbsentEntryIsNotOwned(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)
	err := h.store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          "/missing",
		OwnerID:           "worker-a",
		LeaseToken:        "token",
		HTMLPointer:       "s3://bucket/a.html",
		GeneratedAtUnix:   h.clock(),
		RevalidateSeconds: 60,
	})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeNotOwner, isrcreation.ErrorCode(err))
}

func TestReleaseFreesExactlyOneSlotAndIsIdempotent(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)
	lease, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)

	release := isrcreation.ReleaseInput{CacheKey: "/a", OwnerID: "worker-a", LeaseToken: lease.LeaseToken}
	require.NoError(t, h.store.Release(ctx, release))
	assert.Equal(t, int64(0), h.requireBudget(t).ActiveEntries)
	require.NoError(t, h.store.Release(ctx, release), "a retried release is a no-op success")
	assert.Equal(t, int64(0), h.requireBudget(t).ActiveEntries, "a retried release never double counts")

	// The slot is reusable again.
	_, err = h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/b", OwnerID: "worker-b"})
	require.NoError(t, err)
}

func TestReleaseOfACommittedEntryNeverDeletesFreshContent(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)
	lease, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)
	require.NoError(t, h.store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          "/a",
		OwnerID:           "worker-a",
		LeaseToken:        lease.LeaseToken,
		HTMLPointer:       "s3://bucket/a.html",
		GeneratedAtUnix:   h.clock(),
		RevalidateSeconds: 60,
	}))

	require.NoError(t, h.store.Release(ctx, isrcreation.ReleaseInput{
		CacheKey:   "/a",
		OwnerID:    "worker-a",
		LeaseToken: lease.LeaseToken,
	}))
	_, fresh, err := h.store.Get(ctx, "/a", 0)
	require.NoError(t, err)
	assert.True(t, fresh, "a release never deletes fresh content")
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries)
}

func TestInvalidatePurgesAndFreesTheSlot(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)
	_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)

	require.NoError(t, h.store.Invalidate(ctx, isrcreation.InvalidateInput{CacheKey: "/a"}))
	assert.Equal(t, int64(0), h.requireBudget(t).ActiveEntries)
	require.NoError(t, h.store.Invalidate(ctx, isrcreation.InvalidateInput{CacheKey: "/a"}),
		"invalidating an absent entry is a no-op success")
	assert.Equal(t, int64(0), h.requireBudget(t).ActiveEntries)
}

func TestAcquireRetriesALostConditionAndThenRefuses(t *testing.T) {
	ctx := context.Background()
	// The token hook runs after the classification and before the transaction, so
	// it stands in for another instance that moved the budget in that window.
	var h *harness
	h = newHarness(t, 1, func(cfg *isrcreation.Config) {
		cfg.Token = func() string {
			h.seedBudget(t, 1, 1)
			return "contended-token"
		}
	})

	_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeCapacityExceeded, isrcreation.ErrorCode(err))
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries)
}

func TestAcquireExhaustsBoundedAttempts(t *testing.T) {
	ctx := context.Background()
	var h *harness
	h = newHarness(t, 2, func(cfg *isrcreation.Config) {
		cfg.MaxAttempts = 1
		cfg.Token = func() string {
			h.seedBudget(t, 2, 2)
			return "contended-token"
		}
	})

	_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeContended, isrcreation.ErrorCode(err),
		"a bounded number of lost conditions is a refusal, never a write")
}

func TestAcquireRejectsMalformedInput(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)

	_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "", OwnerID: "worker-a"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeInvalidRequest, isrcreation.ErrorCode(err))

	_, err = h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeInvalidRequest, isrcreation.ErrorCode(err))

	_, _, err = h.store.Get(ctx, "", 0)
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeInvalidRequest, isrcreation.ErrorCode(err))

	require.Error(t, h.store.Release(ctx, isrcreation.ReleaseInput{CacheKey: "/a"}))
	require.Error(t, h.store.Release(ctx, isrcreation.ReleaseInput{CacheKey: "/a", OwnerID: "worker-a"}))
	require.Error(t, h.store.Invalidate(ctx, isrcreation.InvalidateInput{}))
	require.Error(t, h.store.Commit(ctx, isrcreation.CommitInput{CacheKey: "/a"}))
}

// repro_TT_ISR_CREATION/migration: a row written before the schema attribute
// existed keeps working, an unknown schema fails closed, and the budget keeps its
// shape across a converge.
func TestReproISRCreationMigration(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)

	// A legacy scope: budget and entry rows with no schemaVersion attribute.
	partition, err := testScope().BudgetPartitionKey()
	require.NoError(t, err)
	require.NoError(t, h.fake.Seed(testTable,
		map[string]types.AttributeValue{
			"pk":            &types.AttributeValueMemberS{Value: partition},
			"sk":            &types.AttributeValueMemberS{Value: isrcreation.BudgetSortKey},
			"capacityLimit": &types.AttributeValueMemberN{Value: "2"},
			"activeEntries": &types.AttributeValueMemberN{Value: "1"},
		},
	))
	_, legacySK, err := isrcreation.EntryKey(testScope(), "/legacy")
	require.NoError(t, err)
	require.NoError(t, h.fake.Seed(testTable, map[string]types.AttributeValue{
		"pk":             &types.AttributeValueMemberS{Value: partition},
		"sk":             &types.AttributeValueMemberS{Value: legacySK},
		"creationState":  &types.AttributeValueMemberS{Value: isrcreation.StateFresh},
		"freshUntil":     &types.AttributeValueMemberN{Value: "900"},
		"generatedAt":    &types.AttributeValueMemberN{Value: "800"},
		"htmlPointer":    &types.AttributeValueMemberS{Value: "s3://bucket/legacy.html"},
		"leaseExpiresAt": &types.AttributeValueMemberN{Value: "850"},
	}))

	view, fresh, err := h.store.Get(ctx, "/legacy", 0)
	require.NoError(t, err)
	assert.False(t, fresh, "the legacy entry is read on the same clock rules")
	assert.Equal(t, "s3://bucket/legacy.html", view.HTMLPointer)

	result, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/legacy", OwnerID: "worker-a"})
	require.NoError(t, err)
	assert.Equal(t, isrcreation.KindAdmitTakeover, result.Kind,
		"a legacy expired entry is taken over without consuming a second slot")
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries)

	// An unknown schema on the budget fails closed.
	require.NoError(t, h.fake.Seed(testTable, map[string]types.AttributeValue{
		"pk":            &types.AttributeValueMemberS{Value: partition},
		"sk":            &types.AttributeValueMemberS{Value: isrcreation.BudgetSortKey},
		"schemaVersion": &types.AttributeValueMemberS{Value: "77"},
		"capacityLimit": &types.AttributeValueMemberN{Value: "2"},
		"activeEntries": &types.AttributeValueMemberN{Value: "0"},
	}))
	_, err = h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/new", OwnerID: "worker-a"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeSchemaUnsupported, isrcreation.ErrorCode(err))

	// An unknown schema on an entry row fails closed as well.
	require.NoError(t, h.fake.Seed(testTable, map[string]types.AttributeValue{
		"pk":            &types.AttributeValueMemberS{Value: partition},
		"sk":            &types.AttributeValueMemberS{Value: legacySK},
		"schemaVersion": &types.AttributeValueMemberS{Value: "77"},
		"creationState": &types.AttributeValueMemberS{Value: isrcreation.StateFresh},
		"freshUntil":    &types.AttributeValueMemberN{Value: "5000"},
	}))
	_, _, err = h.store.Get(ctx, "/legacy", 0)
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeSchemaUnsupported, isrcreation.ErrorCode(err))
}

func TestBudgetAndGetReportAbsence(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)

	budget, err := h.store.Budget(ctx)
	require.NoError(t, err)
	assert.Nil(t, budget)

	view, fresh, err := h.store.Get(ctx, "/absent", 0)
	require.NoError(t, err)
	assert.False(t, fresh)
	assert.Equal(t, isrcreation.EntryView{}, view)
}

func TestReapLimitIsBounded(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)
	_, err := h.store.ReapExpired(ctx, 0, -1)
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeInvalidRequest, isrcreation.ErrorCode(err))

	_, err = h.store.ReapExpired(ctx, 0, isrcreation.MaxReapLimit+1)
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeInvalidRequest, isrcreation.ErrorCode(err))
}

func TestReapSkipsAnEntryReclaimedBetweenQueryAndDelete(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 3)
	lease, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.NoError(t, err)
	require.Equal(t, int64(1), h.requireBudget(t).ActiveEntries)

	// Re-commit the entry so it is fresh again while a stale candidate row for the
	// same key is what a racing reaper would have read.
	h.setClock(lease.LeaseExpiresAt + 1)
	renewed, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-b"})
	require.NoError(t, err)
	require.NoError(t, h.store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          "/a",
		OwnerID:           "worker-b",
		LeaseToken:        renewed.LeaseToken,
		HTMLPointer:       "s3://bucket/a.html",
		GeneratedAtUnix:   h.clock(),
		RevalidateSeconds: 60,
	}))
	reaped, err := h.store.ReapExpired(ctx, 0, 10)
	require.NoError(t, err)
	assert.Equal(t, 0, reaped.Reaped)
	assert.Equal(t, int64(1), h.requireBudget(t).ActiveEntries)
}

func TestAcquireReportsUnexpectedStoreErrors(t *testing.T) {
	ctx := context.Background()
	h := newHarness(t, 2)
	h.fake.QueueTransactionError(errors.New("ddb down"))

	_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/a", OwnerID: "worker-a"})
	require.Error(t, err)
	assert.False(t, errors.Is(err, theorydbErrors.ErrConditionFailed))
}
