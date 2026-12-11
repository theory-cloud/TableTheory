package isrcreation_test

import (
	"context"
	"sync"
	"testing"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/isrcreation"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// A strongly consistent read is part of the accounting contract, not an
// optimization: the admission decision re-classifies whatever a read returned,
// so an eventually consistent read can see an absent budget after another
// instance created one, or miss the lease it just lost. The conditional write
// stays the authority for what is *written*; the read is the authority for what
// is *decided*, and a stale decision writes a refusal or a lost update that the
// condition then has to absorb.
//
// This control records the request the store actually compiles and fails when any
// read path leaves ConsistentRead unset (nil) instead of true. It is the Go peer
// of the TypeScript/Python assertions on the same fixture section.

// readRecorder wraps the stateful fake so a control can inspect the requests the
// framework compiled, not the results it returned.
type readRecorder struct {
	*fakedb.Fake

	gets    []*dynamodb.GetItemInput
	queries []*dynamodb.QueryInput
	mu      sync.Mutex
}

func newReadRecorder() *readRecorder {
	return &readRecorder{Fake: fakedb.New()}
}

func (r *readRecorder) GetItem(
	ctx context.Context,
	params *dynamodb.GetItemInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.GetItemOutput, error) {
	r.mu.Lock()
	r.gets = append(r.gets, params)
	r.mu.Unlock()
	return r.Fake.GetItem(ctx, params, optFns...)
}

func (r *readRecorder) Query(
	ctx context.Context,
	params *dynamodb.QueryInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.QueryOutput, error) {
	r.mu.Lock()
	r.queries = append(r.queries, params)
	r.mu.Unlock()
	return r.Fake.Query(ctx, params, optFns...)
}

// mark returns the current read cursors so a caller can attribute the requests
// one store call added.
func (r *readRecorder) mark() (int, int) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return len(r.gets), len(r.queries)
}

// addedSince returns the reads one store call issued.
func (r *readRecorder) addedSince(getMark, queryMark int) ([]*dynamodb.GetItemInput, []*dynamodb.QueryInput) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.gets[getMark:], r.queries[queryMark:]
}

type readConsistencyHarness struct {
	recorder *readRecorder
	store    *isrcreation.Store
	now      int64
}

func newReadConsistencyHarness(t *testing.T, capacity int64) *readConsistencyHarness {
	t.Helper()
	h := &readConsistencyHarness{recorder: newReadRecorder(), now: 1_000}
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, h.recorder)
	require.NoError(t, err)
	require.NoError(t, db.CreateTable(&testEntry{}))
	store, err := isrcreation.Open(db, testModels(), isrcreation.Config{
		Scope:           testScope(),
		CapacityLimit:   capacity,
		TTLGraceSeconds: 3_600,
		Now:             func() int64 { return h.now },
		Token:           func() string { return "token-fixed" },
	})
	require.NoError(t, err)
	h.store = store
	return h
}

// repro_TT_ISR_CREATION/strongly_consistent_reads: every read an admission
// decision depends on is issued with ConsistentRead=true.
func TestReproISRCreationStronglyConsistentReads(t *testing.T) {
	ctx := context.Background()
	h := newReadConsistencyHarness(t, 2)

	type readStep struct {
		// run drives one store path.
		run func(t *testing.T)
		// name labels the step.
		name string
		// kind is the read the step is required to issue: "" for a step that only
		// has to respect the invariant, get for a GetItem, query for a Query.
		kind string
	}

	steps := []readStep{
		{
			name: "scope read before any budget exists",
			kind: "get",
			run: func(t *testing.T) {
				budget, err := h.store.Budget(ctx)
				require.NoError(t, err)
				assert.Nil(t, budget, "an unadmitted scope has no budget row")
			},
		},
		{
			name: "get on a missing entry",
			kind: "get",
			run: func(t *testing.T) {
				_, fresh, err := h.store.Get(ctx, "/products/red?color=red", 0)
				require.NoError(t, err)
				assert.False(t, fresh)
			},
		},
		{
			name: "ensure the scope",
			run: func(t *testing.T) {
				require.NoError(t, h.store.EnsureScope(ctx, h.now))
			},
		},
		{
			name: "acquire reads the entry and the budget",
			kind: "get",
			run: func(t *testing.T) {
				result, err := h.store.Acquire(ctx, isrcreation.AcquireInput{
					CacheKey: "/products/red?color=red",
					OwnerID:  "worker-a",
				})
				require.NoError(t, err)
				require.True(t, result.Admitted)
			},
		},
		{
			name: "commit publishes under the lease it holds",
			run: func(t *testing.T) {
				require.NoError(t, h.store.Commit(ctx, isrcreation.CommitInput{
					CacheKey:          "/products/red?color=red",
					OwnerID:           "worker-a",
					LeaseToken:        "token-fixed",
					HTMLPointer:       "s3://bucket/red.html",
					GeneratedAtUnix:   h.now,
					RevalidateSeconds: 60,
					StatusCode:        200,
				}))
			},
		},
		{
			name: "get on a committed entry",
			kind: "get",
			run: func(t *testing.T) {
				_, fresh, err := h.store.Get(ctx, "/products/red?color=red", 0)
				require.NoError(t, err)
				assert.True(t, fresh)
			},
		},
		{
			name: "a commit that lost its lease re-reads to classify",
			kind: "get",
			run: func(t *testing.T) {
				h.now += 5
				_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{
					CacheKey: "/products/blue?color=blue",
					OwnerID:  "worker-b",
				})
				require.NoError(t, err)
				err = h.store.Commit(ctx, isrcreation.CommitInput{
					CacheKey:          "/products/blue?color=blue",
					OwnerID:           "worker-b",
					LeaseToken:        "a-token-this-owner-does-not-hold",
					HTMLPointer:       "s3://bucket/blue.html",
					GeneratedAtUnix:   h.now,
					RevalidateSeconds: 60,
					StatusCode:        200,
				})
				require.Equal(t, isrcreation.CodeNotOwner, isrcreation.ErrorCode(err))
			},
		},
		{
			name: "a release that lost its lease re-reads to classify",
			kind: "get",
			run: func(t *testing.T) {
				err := h.store.Release(ctx, isrcreation.ReleaseInput{
					CacheKey:   "/products/blue?color=blue",
					OwnerID:    "worker-c",
					LeaseToken: "a-token-this-owner-does-not-hold",
				})
				require.Equal(t, isrcreation.CodeNotOwner, isrcreation.ErrorCode(err))
			},
		},
		{
			name: "invalidate re-reads the row it could not delete",
			kind: "get",
			run: func(t *testing.T) {
				require.NoError(t, h.store.Invalidate(ctx, isrcreation.InvalidateInput{
					CacheKey: "/products/green?color=green",
				}))
			},
		},
		{
			name: "reaping queries the expired rows",
			kind: "query",
			run: func(t *testing.T) {
				h.now += 10_000
				_, err := h.store.ReapExpired(ctx, h.now, 5)
				require.NoError(t, err)
			},
		},
	}

	for _, step := range steps {
		t.Run(step.name, func(t *testing.T) {
			getsBefore, queriesBefore := h.recorder.mark()
			step.run(t)
			gets, queries := h.recorder.addedSince(getsBefore, queriesBefore)

			switch step.kind {
			case "get":
				require.NotEmpty(t, gets, "this path must issue at least one GetItem")
			case "query":
				require.NotEmpty(t, queries, "this path must issue a Query")
			}

			// The invariant: whatever this path read, it read strongly
			// consistently. A nil ConsistentRead is the eventually consistent
			// default and is exactly the regression this control exists for.
			for _, get := range gets {
				require.NotNil(t, get.ConsistentRead,
					"every store read must request a strongly consistent GetItem, not leave ConsistentRead unset")
				assert.True(t, *get.ConsistentRead,
					"every store read must request a strongly consistent GetItem")
			}
			for _, query := range queries {
				require.NotNil(t, query.ConsistentRead,
					"a reaping query must request a strongly consistent read, not leave ConsistentRead unset")
				assert.True(t, *query.ConsistentRead,
					"a reaping query must request a strongly consistent read")
			}
		})
	}
}

// recordIsrCreationReadRequests drives every store path that reads the model and
// returns the requests it compiled, so the shared fixture column and the repro
// control assert the same recorded evidence.
func recordIsrCreationReadRequests(t *testing.T) ([]*dynamodb.GetItemInput, []*dynamodb.QueryInput) {
	t.Helper()
	ctx := context.Background()
	h := newReadConsistencyHarness(t, 2)

	_, err := h.store.Budget(ctx)
	require.NoError(t, err)
	_, _, err = h.store.Get(ctx, "/products/red?color=red", 0)
	require.NoError(t, err)
	_, err = h.store.Acquire(ctx, isrcreation.AcquireInput{
		CacheKey: "/products/red?color=red",
		OwnerID:  "worker-a",
	})
	require.NoError(t, err)
	h.now += 10_000
	_, err = h.store.ReapExpired(ctx, h.now, 5)
	require.NoError(t, err)

	h.recorder.mu.Lock()
	defer h.recorder.mu.Unlock()
	return append([]*dynamodb.GetItemInput(nil), h.recorder.gets...),
		append([]*dynamodb.QueryInput(nil), h.recorder.queries...)
}

// The fixture section is only a control if a false row fails it. This is the
// failing-first peer of the TypeScript and Python checks: it takes the shipped
// read_consistency rows, adds one eventually consistent row beside the true rows
// for the same op, and requires the checker to name it. Under a per-op OR that
// row is invisible, because the sibling true row already covers the op.
func TestReproISRCreationReadConsistencyRejectsMaskedFalseRow(t *testing.T) {
	fixture := loadAccountingFixture(t)

	require.Empty(t, readConsistencyViolations(fixture.ReadConsistency),
		"the shipped fixture rows must all pin a strongly consistent read")

	masked := append([]fixtureReadConsistency(nil), fixture.ReadConsistency...)
	masked = append(masked, fixtureReadConsistency{
		Name:           "a masked eventually consistent entry read",
		Op:             "get_item",
		ConsistentRead: false,
	})
	violations := readConsistencyViolations(masked)
	require.NotEmpty(t, violations,
		"a false row must fail even when a true row covers the same op")
	assert.Contains(t, violations, "a masked eventually consistent entry read: consistent_read must be true")

	// A flipped shipped row is the same defect without an invented name: the
	// section must fail on the row that declares it, not on the op it leaves.
	flipped := append([]fixtureReadConsistency(nil), fixture.ReadConsistency...)
	flipped[0].ConsistentRead = false
	violations = readConsistencyViolations(flipped)
	require.NotEmpty(t, violations)
	assert.Contains(t, violations, flipped[0].Name+": consistent_read must be true")

	// Coverage is still required: a section that stops declaring an op is a
	// missing statement, not a vacuously satisfied one.
	onlyGets := make([]fixtureReadConsistency, 0, len(fixture.ReadConsistency))
	for _, row := range fixture.ReadConsistency {
		if row.Op != "query" {
			onlyGets = append(onlyGets, row)
		}
	}
	require.NotEmpty(t, readConsistencyViolations(onlyGets))

	unknown := []fixtureReadConsistency{{Name: "an unknown op", Op: "scan"}}
	assert.Contains(t, readConsistencyViolations(unknown),
		`an unknown op: op "scan" is not one of [get_item query]`)
}
