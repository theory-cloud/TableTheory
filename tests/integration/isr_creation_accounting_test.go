package integration

import (
	"context"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/config"
	"github.com/aws/aws-sdk-go-v2/credentials"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/isrcreation"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
)

// Fleet-wide ISR creation accounting against DynamoDB Local.
//
// These are the DynamoDB-backed controls for THE-3799: the conditional writes,
// the count and the refusal classes are all resolved by the real service, with
// each store instance on its own TableTheory DB handle so a per-process bound
// cannot pass by accident.

// Every ISR integration test below owns its own table. Go binds a table name to a
// model type, so a per-test marker type is what gives the test a per-test table:
// two sequential tests cannot clear, observe, or delete each other's accounting
// state, and the table a test writes is the table it reads back.
const isrAccountingTablePrefix = "isr_creation_accounting_it"

func isrAccountingTableFor[T any]() string {
	marker := reflect.TypeOf(*new(T))
	return isrAccountingTablePrefix + "_" + strings.ToLower(marker.Name())
}

type isrAccountingBudgetFor[T any] struct{ isrcreation.BudgetRow }

func (isrAccountingBudgetFor[T]) TableName() string { return isrAccountingTableFor[T]() }

type isrAccountingEntryFor[T any] struct{ isrcreation.EntryRow }

func (isrAccountingEntryFor[T]) TableName() string { return isrAccountingTableFor[T]() }

func isrAccountingModelsFor[T any]() isrcreation.Models {
	return isrcreation.Models{
		NewBudget: func(pk, sk string) (any, *isrcreation.BudgetRow) {
			model := &isrAccountingBudgetFor[T]{BudgetRow: isrcreation.BudgetRow{PK: pk, SK: sk}}
			return model, &model.BudgetRow
		},
		NewEntry: func(pk, sk string) (any, *isrcreation.EntryRow) {
			model := &isrAccountingEntryFor[T]{EntryRow: isrcreation.EntryRow{PK: pk, SK: sk}}
			return model, &model.EntryRow
		},
		NewEntryPage: func() (any, func() []isrcreation.EntryRow) {
			return isrcreation.EntryPage([]isrAccountingEntryFor[T]{}, func(e *isrAccountingEntryFor[T]) *isrcreation.EntryRow {
				return &e.EntryRow
			})
		},
	}
}

// The per-test table markers. Each is its own type, so each test's model
// instantiation resolves to its own table name.
type (
	isrTablePerInstanceCapBypass          struct{}
	isrTableCrossInstanceContention       struct{}
	isrTableDuplicateAcquireCommitRelease struct{}
	isrTableOwnerMismatch                 struct{}
	isrTableExpiry                        struct{}
	isrTableMissingFreshEntryRefusal      struct{}
	isrTableMigration                     struct{}
	isrTableStronglyConsistentReads       struct{}
	isrTableSequentialIsolation           struct{}
)

type isrClock struct {
	mu  sync.Mutex
	now int64
}

func (c *isrClock) Now() int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.now
}

func (c *isrClock) Advance(seconds int64) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.now += seconds
}

// newISRAccountingInstance builds one fleet member: its own TableTheory DB
// handle and its own accounting store over the test's table.
func newISRAccountingInstance[T any](t *testing.T, capacity int64, clock *isrClock, owner string) *isrcreation.Store {
	t.Helper()
	db, err := tabletheory.New(session.Config{
		Region:   "us-east-1",
		Endpoint: TestEndpoint(),
		AWSConfigOptions: []func(*config.LoadOptions) error{
			config.WithCredentialsProvider(credentials.NewStaticCredentialsProvider("dummy", "dummy", "")),
			config.WithRegion("us-east-1"),
		},
	})
	require.NoError(t, err)
	counter := 0
	store, err := isrcreation.Open(db, isrAccountingModelsFor[T](), isrcreation.Config{
		Scope:           isrAccountingScope(),
		CapacityLimit:   capacity,
		TTLGraceSeconds: 3600,
		Now:             clock.Now,
		Token: func() string {
			counter++
			return owner + "-token-" + time.Duration(counter).String()
		},
	})
	require.NoError(t, err)
	return store
}

func isrAccountingScope() isrcreation.Scope {
	return isrcreation.Scope{
		Tenant: "acme",
		Route:  "/products/{slug}",
		Policy: "isr-policy-contract",
	}
}

// putLegacyISRBudget seeds a budget row written before the accounting schema
// carried a version.
func putLegacyISRBudget[T any](t *testing.T, testCtx *TestContext, partition string, capacity, active int64) {
	t.Helper()
	_, err := testCtx.DynamoDBClient.PutItem(context.Background(), &dynamodb.PutItemInput{
		TableName: aws.String(isrAccountingTableFor[T]()),
		Item: map[string]types.AttributeValue{
			"pk":            &types.AttributeValueMemberS{Value: partition},
			"sk":            &types.AttributeValueMemberS{Value: isrcreation.BudgetSortKey},
			"capacityLimit": &types.AttributeValueMemberN{Value: formatISRInt(capacity)},
			"activeEntries": &types.AttributeValueMemberN{Value: formatISRInt(active)},
		},
	})
	require.NoError(t, err)
}

func formatISRInt(value int64) string {
	if value == 0 {
		return "0"
	}
	digits := make([]byte, 0, 20)
	for value > 0 {
		digits = append([]byte{byte('0' + value%10)}, digits...)
		value /= 10
	}
	return string(digits)
}

// putLegacyISREntry seeds an entry row the way a pre-schema-version writer would:
// no schemaVersion attribute, no lifecycle timestamps.
func putLegacyISREntry[T any](t *testing.T, testCtx *TestContext, partition, sortKey, pointer string) {
	t.Helper()
	_, err := testCtx.DynamoDBClient.PutItem(context.Background(), &dynamodb.PutItemInput{
		TableName: aws.String(isrAccountingTableFor[T]()),
		Item: map[string]types.AttributeValue{
			"pk":                &types.AttributeValueMemberS{Value: partition},
			"sk":                &types.AttributeValueMemberS{Value: sortKey},
			"creationState":     &types.AttributeValueMemberS{Value: isrcreation.StateFresh},
			"freshUntil":        &types.AttributeValueMemberN{Value: "1000"},
			"generatedAt":       &types.AttributeValueMemberN{Value: "900"},
			"htmlPointer":       &types.AttributeValueMemberS{Value: pointer},
			"revalidateSeconds": &types.AttributeValueMemberN{Value: "100"},
		},
	})
	require.NoError(t, err)
}

// setupISRAccountingTable prepares this test's own table and drops it when the
// test ends, so the suite's cleanup is bounded to the tables it created.
func setupISRAccountingTable[T any](t *testing.T) *TestContext {
	t.Helper()
	testCtx := InitTestDB(t)
	model := &isrAccountingEntryFor[T]{}
	testCtx.CreateTableIfNotExists(t, model)
	t.Cleanup(func() {
		testCtx.DropOwnedTable(t, model)
	})
	return testCtx
}

func requireISRActiveEntries(t *testing.T, store *isrcreation.Store, expected int64) {
	t.Helper()
	budget, err := store.Budget(context.Background())
	require.NoError(t, err)
	require.NotNil(t, budget, "the scope budget must exist")
	assert.Equal(t, expected, budget.ActiveEntries)
}

// repro_TT_ISR_CREATION/per_instance_cap_bypass (integration): two stores with
// independent DB handles share one budget, so a third distinct creation is
// refused even though each store would allow two.
func TestReproISRCreationIntegrationPerInstanceCapBypass(t *testing.T) {
	setupISRAccountingTable[isrTablePerInstanceCapBypass](t)
	ctx := context.Background()
	clock := &isrClock{now: 1_000_000}

	staging := newISRAccountingInstance[isrTablePerInstanceCapBypass](t, 2, clock, "worker-a")
	production := newISRAccountingInstance[isrTablePerInstanceCapBypass](t, 2, clock, "worker-b")

	_, err := staging.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/products/red?color=red", OwnerID: "worker-a"})
	require.NoError(t, err)
	_, err = production.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/products/blue?color=blue", OwnerID: "worker-b"})
	require.NoError(t, err)

	_, err = production.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/products/green?color=green", OwnerID: "worker-b"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeCapacityExceeded, isrcreation.ErrorCode(err),
		"the cap is the fleet's, not the instance's")
	requireISRActiveEntries(t, production, 2)
}

// repro_TT_ISR_CREATION/cross_instance_contention (integration): twelve
// concurrent contenders across two instances admit exactly the capacity.
func TestReproISRCreationIntegrationCrossInstanceContention(t *testing.T) {
	setupISRAccountingTable[isrTableCrossInstanceContention](t)
	ctx := context.Background()
	clock := &isrClock{now: 2_000_000}

	first := newISRAccountingInstance[isrTableCrossInstanceContention](t, 4, clock, "instance-a")
	second := newISRAccountingInstance[isrTableCrossInstanceContention](t, 4, clock, "instance-b")
	require.NoError(t, first.EnsureScope(ctx, 0))

	stores := []*isrcreation.Store{first, second}
	var waitGroup sync.WaitGroup
	errs := make([]error, 12)
	for i := 0; i < 12; i++ {
		waitGroup.Add(1)
		go func(index int) {
			defer waitGroup.Done()
			_, err := stores[index%2].Acquire(ctx, isrcreation.AcquireInput{
				CacheKey: "/contended/" + time.Duration(index).String(),
				OwnerID:  "worker-" + time.Duration(index).String(),
			})
			errs[index] = err
		}(i)
	}
	waitGroup.Wait()

	admitted := 0
	for _, err := range errs {
		switch {
		case err == nil:
			admitted++
		case isrcreation.ErrorCode(err) == isrcreation.CodeCapacityExceeded:
		case isrcreation.ErrorCode(err) == isrcreation.CodeContended:
		default:
			t.Fatalf("unexpected acquire error: %v", err)
		}
	}
	assert.Equal(t, 4, admitted, "strongly consistent conditional writes bound the fleet")
	requireISRActiveEntries(t, first, int64(admitted))
}

// repro_TT_ISR_CREATION/duplicate_acquire_commit_release (integration): retries of
// every operation are idempotent and never move the count twice.
func TestReproISRCreationIntegrationDuplicateAcquireCommitRelease(t *testing.T) {
	setupISRAccountingTable[isrTableDuplicateAcquireCommitRelease](t)
	ctx := context.Background()
	clock := &isrClock{now: 3_000_000}
	store := newISRAccountingInstance[isrTableDuplicateAcquireCommitRelease](t, 3, clock, "worker-a")
	cacheKey := "/products/retry?color=red"

	first, err := store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: cacheKey, OwnerID: "worker-a"})
	require.NoError(t, err)
	clock.Advance(5)
	retried, err := store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: cacheKey, OwnerID: "worker-a"})
	require.NoError(t, err)
	assert.Equal(t, isrcreation.KindRenew, retried.Kind)
	assert.Equal(t, first.LeaseToken, retried.LeaseToken)
	requireISRActiveEntries(t, store, 1)

	commit := isrcreation.CommitInput{
		CacheKey:          cacheKey,
		OwnerID:           "worker-a",
		LeaseToken:        first.LeaseToken,
		HTMLPointer:       "s3://bucket/retry.html",
		GeneratedAtUnix:   clock.Now(),
		RevalidateSeconds: 60,
		ContentType:       "text/html",
		StatusCode:        200,
		ETag:              "\"etag\"",
	}
	require.NoError(t, store.Commit(ctx, commit))
	require.NoError(t, store.Commit(ctx, commit), "a retried commit is idempotent")
	requireISRActiveEntries(t, store, 1)

	view, fresh, err := store.Get(ctx, cacheKey, 0)
	require.NoError(t, err)
	assert.True(t, fresh)
	assert.Equal(t, "s3://bucket/retry.html", view.HTMLPointer)
	assert.Empty(t, view.LeaseToken, "a committed entry exposes no lease to the consumer")

	// Releasing a committed generation is a no-op: fresh content is preserved.
	require.NoError(t, store.Release(ctx, isrcreation.ReleaseInput{
		CacheKey: cacheKey, OwnerID: "worker-a", LeaseToken: first.LeaseToken,
	}))
	requireISRActiveEntries(t, store, 1)

	// A separate key releases exactly once even when released twice.
	leased, err := store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/products/abandoned", OwnerID: "worker-a"})
	require.NoError(t, err)
	release := isrcreation.ReleaseInput{CacheKey: "/products/abandoned", OwnerID: "worker-a", LeaseToken: leased.LeaseToken}
	require.NoError(t, store.Release(ctx, release))
	require.NoError(t, store.Release(ctx, release))
	requireISRActiveEntries(t, store, 1)
}

// repro_TT_ISR_CREATION/owner_mismatch (integration): a foreign owner can neither
// steal a live lease nor commit or release it.
func TestReproISRCreationIntegrationOwnerMismatch(t *testing.T) {
	setupISRAccountingTable[isrTableOwnerMismatch](t)
	ctx := context.Background()
	clock := &isrClock{now: 4_000_000}
	ownerStore := newISRAccountingInstance[isrTableOwnerMismatch](t, 3, clock, "owner")
	otherStore := newISRAccountingInstance[isrTableOwnerMismatch](t, 3, clock, "intruder")
	cacheKey := "/products/owned?color=red"

	lease, err := ownerStore.Acquire(ctx, isrcreation.AcquireInput{CacheKey: cacheKey, OwnerID: "owner"})
	require.NoError(t, err)

	_, err = otherStore.Acquire(ctx, isrcreation.AcquireInput{CacheKey: cacheKey, OwnerID: "intruder"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeLeaseHeld, isrcreation.ErrorCode(err))

	err = otherStore.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          cacheKey,
		OwnerID:           "intruder",
		LeaseToken:        lease.LeaseToken,
		HTMLPointer:       "s3://bucket/stolen.html",
		GeneratedAtUnix:   clock.Now(),
		RevalidateSeconds: 60,
	})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeNotOwner, isrcreation.ErrorCode(err))

	err = otherStore.Release(ctx, isrcreation.ReleaseInput{
		CacheKey: cacheKey, OwnerID: "intruder", LeaseToken: lease.LeaseToken,
	})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeNotOwner, isrcreation.ErrorCode(err))
	requireISRActiveEntries(t, ownerStore, 1)

	// The owner can still commit.
	require.NoError(t, ownerStore.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          cacheKey,
		OwnerID:           "owner",
		LeaseToken:        lease.LeaseToken,
		HTMLPointer:       "s3://bucket/owned.html",
		GeneratedAtUnix:   clock.Now(),
		RevalidateSeconds: 60,
	}))
}

// repro_TT_ISR_CREATION/expiry (integration): expired leases are taken over and
// expired entries reaped, and fresh content is never deleted.
func TestReproISRCreationIntegrationExpiry(t *testing.T) {
	setupISRAccountingTable[isrTableExpiry](t)
	ctx := context.Background()
	clock := &isrClock{now: 5_000_000}
	store := newISRAccountingInstance[isrTableExpiry](t, 2, clock, "worker-a")
	cacheKey := "/products/expiring?color=red"

	lease, err := store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: cacheKey, OwnerID: "worker-a"})
	require.NoError(t, err)

	reaped, err := store.ReapExpired(ctx, 0, 10)
	require.NoError(t, err)
	assert.Equal(t, 0, reaped.Reaped, "a live lease is never reaped")

	clock.Advance(lease.LeaseExpiresAt - clock.Now() + 1)
	takeover, err := store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: cacheKey, OwnerID: "worker-b"})
	require.NoError(t, err)
	assert.Equal(t, isrcreation.KindAdmitTakeover, takeover.Kind)
	assert.NotEqual(t, lease.LeaseToken, takeover.LeaseToken)
	requireISRActiveEntries(t, store, 1)

	require.NoError(t, store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          cacheKey,
		OwnerID:           "worker-b",
		LeaseToken:        takeover.LeaseToken,
		HTMLPointer:       "s3://bucket/expiring.html",
		GeneratedAtUnix:   clock.Now(),
		RevalidateSeconds: 30,
	}))
	reaped, err = store.ReapExpired(ctx, 0, 10)
	require.NoError(t, err)
	assert.Equal(t, 0, reaped.Reaped, "fresh content is never reaped")

	clock.Advance(31)
	reaped, err = store.ReapExpired(ctx, 0, 10)
	require.NoError(t, err)
	assert.Equal(t, 1, reaped.Reaped)
	requireISRActiveEntries(t, store, 0)

	_, fresh, err := store.Get(ctx, cacheKey, 0)
	require.NoError(t, err)
	assert.False(t, fresh, "a reaped entry is gone, not stale-served")
}

// repro_TT_ISR_CREATION/missing_fresh_entry_refusal (integration): a miss with the
// budget full refuses with the typed capacity error and writes nothing.
func TestReproISRCreationIntegrationMissingFreshEntryRefusal(t *testing.T) {
	setupISRAccountingTable[isrTableMissingFreshEntryRefusal](t)
	ctx := context.Background()
	clock := &isrClock{now: 6_000_000}
	store := newISRAccountingInstance[isrTableMissingFreshEntryRefusal](t, 1, clock, "worker-a")

	lease, err := store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/products/first", OwnerID: "worker-a"})
	require.NoError(t, err)
	require.NoError(t, store.Commit(ctx, isrcreation.CommitInput{
		CacheKey:          "/products/first",
		OwnerID:           "worker-a",
		LeaseToken:        lease.LeaseToken,
		HTMLPointer:       "s3://bucket/first.html",
		GeneratedAtUnix:   clock.Now(),
		RevalidateSeconds: 600,
	}))

	before, err := store.Budget(ctx)
	require.NoError(t, err)

	_, err = store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/products/second", OwnerID: "worker-b"})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeCapacityExceeded, isrcreation.ErrorCode(err))

	after, err := store.Budget(ctx)
	require.NoError(t, err)
	assert.Equal(t, before.ActiveEntries, after.ActiveEntries, "a refusal moves no counter")

	_, _, err = store.Get(ctx, "/products/second", 0)
	require.NoError(t, err, "a refusal creates no row")
}

// repro_TT_ISR_CREATION/legacy_rows (integration): rows without schemaVersion keep
// working, unknown versions fail closed, and the capacity converges only when the
// scope is idle.
func TestReproISRCreationIntegrationMigration(t *testing.T) {
	testCtx := setupISRAccountingTable[isrTableMigration](t)
	ctx := context.Background()
	clock := &isrClock{now: 7_000_000}
	store := newISRAccountingInstance[isrTableMigration](t, 2, clock, "worker-a")

	// Seed a scope written before the accounting schema existed: a budget and an
	// entry row with no schemaVersion attribute, and the entry already stale.
	partition, err := isrAccountingScope().BudgetPartitionKey()
	require.NoError(t, err)
	_, legacySK, err := isrcreation.EntryKey(isrAccountingScope(), "/products/legacy")
	require.NoError(t, err)
	putLegacyISRBudget[isrTableMigration](t, testCtx, partition, 2, 1)
	putLegacyISREntry[isrTableMigration](t, testCtx, partition, legacySK, "s3://bucket/legacy.html")

	view, fresh, err := store.Get(ctx, "/products/legacy", 0)
	require.NoError(t, err)
	assert.False(t, fresh)
	assert.Equal(t, "s3://bucket/legacy.html", view.HTMLPointer)

	require.NoError(t, store.EnsureScope(ctx, 0), "an existing budget with the same capacity is a no-op")
	result, err := store.Acquire(ctx, isrcreation.AcquireInput{CacheKey: "/products/legacy", OwnerID: "worker-a"})
	require.NoError(t, err)
	assert.Equal(t, isrcreation.KindAdmitTakeover, result.Kind,
		"a legacy stale entry is renewed in place instead of consuming a new slot")

	requireISRActiveEntries(t, store, 1)

	// A different capacity refuses while entries are live.
	raised := newISRAccountingInstance[isrTableMigration](t, 5, clock, "worker-b")
	err = raised.EnsureScope(ctx, 0)
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeCapacityConfigMismatch, isrcreation.ErrorCode(err))

	// Once the scope is idle the capacity converges.
	require.NoError(t, store.Release(ctx, isrcreation.ReleaseInput{
		CacheKey: "/products/legacy", OwnerID: "worker-a", LeaseToken: result.LeaseToken,
	}))
	require.NoError(t, raised.EnsureScope(ctx, 0))
	budget, err := raised.Budget(ctx)
	require.NoError(t, err)
	require.NotNil(t, budget)
	assert.Equal(t, int64(5), budget.CapacityLimit)
}

// recordingDynamoAPI records the reads the store issues against DynamoDB Local so
// the read discipline can be asserted on the real wire request, not only on the
// compiled one.
type recordingDynamoAPI struct {
	*dynamodb.Client

	gets    []*dynamodb.GetItemInput
	queries []*dynamodb.QueryInput
	mu      sync.Mutex
}

func (r *recordingDynamoAPI) GetItem(
	ctx context.Context,
	params *dynamodb.GetItemInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.GetItemOutput, error) {
	r.mu.Lock()
	r.gets = append(r.gets, params)
	r.mu.Unlock()
	return r.Client.GetItem(ctx, params, optFns...)
}

func (r *recordingDynamoAPI) Query(
	ctx context.Context,
	params *dynamodb.QueryInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.QueryOutput, error) {
	r.mu.Lock()
	r.queries = append(r.queries, params)
	r.mu.Unlock()
	return r.Client.Query(ctx, params, optFns...)
}

func (r *recordingDynamoAPI) reads() ([]*dynamodb.GetItemInput, []*dynamodb.QueryInput) {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]*dynamodb.GetItemInput(nil), r.gets...),
		append([]*dynamodb.QueryInput(nil), r.queries...)
}

// repro_TT_ISR_CREATION/strongly_consistent_reads (integration): every read the
// store issues to DynamoDB Local asks for a strongly consistent read.
func TestReproISRCreationIntegrationStronglyConsistentReads(t *testing.T) {
	setupISRAccountingTable[isrTableStronglyConsistentReads](t)
	ctx := context.Background()

	endpoint := TestEndpoint()
	cfg, err := config.LoadDefaultConfig(ctx,
		config.WithRegion("us-east-1"),
		config.WithCredentialsProvider(credentials.NewStaticCredentialsProvider("dummy", "dummy", "")),
	)
	require.NoError(t, err)
	recorder := &recordingDynamoAPI{Client: dynamodb.NewFromConfig(cfg, func(o *dynamodb.Options) {
		o.BaseEndpoint = &endpoint
	})}

	db, err := tabletheory.NewWithClient(session.Config{
		Region:   "us-east-1",
		Endpoint: endpoint,
	}, recorder)
	require.NoError(t, err)

	clock := &isrClock{now: 8_000_000}
	store, err := isrcreation.Open(db, isrAccountingModelsFor[isrTableStronglyConsistentReads](), isrcreation.Config{
		Scope:           isrAccountingScope(),
		CapacityLimit:   2,
		TTLGraceSeconds: 3_600,
		Now:             clock.Now,
		Token:           func() string { return "token-fixed" },
	})
	require.NoError(t, err)

	_, err = store.Budget(ctx)
	require.NoError(t, err)
	_, _, err = store.Get(ctx, "/products/consistent?color=red", 0)
	require.NoError(t, err)
	_, err = store.Acquire(ctx, isrcreation.AcquireInput{
		CacheKey: "/products/consistent?color=red",
		OwnerID:  "worker-a",
	})
	require.NoError(t, err)
	clock.Advance(10_000)
	_, err = store.ReapExpired(ctx, clock.Now(), 5)
	require.NoError(t, err)

	gets, queries := recorder.reads()
	require.GreaterOrEqual(t, len(gets), 2, "the store must read the entry and the budget")
	require.NotEmpty(t, queries, "reaping must read the expired rows")
	for _, get := range gets {
		require.NotNil(t, get.ConsistentRead,
			"a read left at the eventually consistent default is not the accounting contract")
		assert.True(t, *get.ConsistentRead)
	}
	for _, query := range queries {
		require.NotNil(t, query.ConsistentRead,
			"a reap query left at the eventually consistent default is not the accounting contract")
		assert.True(t, *query.ConsistentRead)
	}
}

// repro_TT_ISR_CREATION/sequential_isolation (integration): two sequential tests
// over the same model do not destroy each other's table. A setup that deleted and
// recreated a live table is the stale-state hazard: the first context's next write
// lands on a table that no longer holds its rows, or - when the recreation loses
// the race - on the previous test's rows.
func TestReproISRCreationIntegrationSequentialIsolation(t *testing.T) {
	first := InitTestDB(t)
	model := &isrAccountingEntryFor[isrTableSequentialIsolation]{}
	first.CreateTableIfNotExists(t, model)
	tableName := isrAccountingTableFor[isrTableSequentialIsolation]()

	// The first test leaves a row behind, exactly as a test that seeds state does.
	_, err := first.DynamoDBClient.PutItem(context.Background(), &dynamodb.PutItemInput{
		TableName: aws.String(tableName),
		Item: map[string]types.AttributeValue{
			"pk": &types.AttributeValueMemberS{Value: "marker"},
			"sk": &types.AttributeValueMemberS{Value: "marker"},
		},
	})
	require.NoError(t, err)

	before, err := first.DynamoDBClient.DescribeTable(context.Background(), &dynamodb.DescribeTableInput{
		TableName: aws.String(tableName),
	})
	require.NoError(t, err)
	require.NotNil(t, before.Table.CreationDateTime)

	// The next sequential test prepares the same model.
	second := InitTestDB(t)
	second.CreateTableIfNotExists(t, model)

	after, err := second.DynamoDBClient.DescribeTable(context.Background(), &dynamodb.DescribeTableInput{
		TableName: aws.String(tableName),
	})
	require.NoError(t, err)
	require.NotNil(t, after.Table.CreationDateTime)
	assert.True(t, after.Table.CreationDateTime.Equal(*before.Table.CreationDateTime),
		"the second setup must adopt the live table, not destroy and recreate it")

	// Adopting still means starting clean, so the next test never inherits rows it
	// did not write.
	marker, err := second.DynamoDBClient.GetItem(context.Background(), &dynamodb.GetItemInput{
		TableName: aws.String(tableName),
		Key: map[string]types.AttributeValue{
			"pk": &types.AttributeValueMemberS{Value: "marker"},
			"sk": &types.AttributeValueMemberS{Value: "marker"},
		},
		ConsistentRead: aws.Bool(true),
	})
	require.NoError(t, err)
	assert.Nil(t, marker.Item, "an adopted table is cleared, so the next test starts clean")

	// The first context's table is still there and still usable.
	_, err = first.DynamoDBClient.DescribeTable(context.Background(), &dynamodb.DescribeTableInput{
		TableName: aws.String(tableName),
	})
	require.NoError(t, err, "the first context's table must survive the second setup")

	// The second context adopted the table, so it does not own it, and its cleanup
	// must not delete it.
	assert.Empty(t, second.OwnedTables(), "an adopted table is not owned by the adopting context")
	require.NoError(t, second.Cleanup())
	_, err = first.DynamoDBClient.DescribeTable(context.Background(), &dynamodb.DescribeTableInput{
		TableName: aws.String(tableName),
	})
	require.NoError(t, err, "cleanup must refuse to delete a table it does not own")
}
