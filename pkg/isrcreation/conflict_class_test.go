package isrcreation_test

import (
	"context"
	"errors"
	"sync"
	"testing"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb"
	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
	"github.com/theory-cloud/tabletheory/v7/pkg/isrcreation"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// A lost attempt is retried and a lost attempt budget is reported as
// isr_creation_contended; nothing else is. These controls pin the classification
// from both sides: a service cancellation that means "another writer moved the
// rows" must land in the contended taxonomy, and a failure that means something
// else must surface as itself rather than as a capacity story.

// countingFake counts the conditional transactions the store attempted so a
// control can prove a refusal never wrote anything.
type countingFake struct {
	*fakedb.Fake

	mu    sync.Mutex
	wrote int
}

func newCountingFake() *countingFake {
	return &countingFake{Fake: fakedb.New()}
}

func (f *countingFake) TransactWriteItems(
	ctx context.Context,
	params *dynamodb.TransactWriteItemsInput,
	optFns ...func(*dynamodb.Options),
) (*dynamodb.TransactWriteItemsOutput, error) {
	f.mu.Lock()
	f.wrote++
	f.mu.Unlock()
	return f.Fake.TransactWriteItems(ctx, params, optFns...)
}

func (f *countingFake) written() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.wrote
}

type conflictHarness struct {
	fake  *countingFake
	store *isrcreation.Store
}

func newConflictHarness(t *testing.T, capacity int64, maxAttempts int) *conflictHarness {
	t.Helper()
	h := &conflictHarness{fake: newCountingFake()}
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, h.fake)
	require.NoError(t, err)
	require.NoError(t, db.CreateTable(&testEntry{}))
	store, err := isrcreation.Open(db, testModels(), isrcreation.Config{
		Scope:           testScope(),
		CapacityLimit:   capacity,
		TTLGraceSeconds: 3_600,
		MaxAttempts:     maxAttempts,
		Now:             func() int64 { return 1_000 },
		Token:           func() string { return "token-fixed" },
	})
	require.NoError(t, err)
	h.store = store
	return h
}

// repro_TT_ISR_CREATION/conflict_exhaustion: a sustained transaction conflict is
// re-read and re-classified, and its exhaustion is the typed contended refusal -
// not a leaked framework error.
func TestReproISRCreationConflictExhaustion(t *testing.T) {
	h := newConflictHarness(t, 3, 2)
	h.fake.QueueTransactionCancellation([]types.CancellationReason{
		{Code: new("TransactionConflict"), Message: new("transaction conflict")},
	})

	_, err := h.store.Acquire(context.Background(), isrcreation.AcquireInput{
		CacheKey: "/products/red?color=red",
		OwnerID:  "worker-a",
	})

	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeContended, isrcreation.ErrorCode(err),
		"a sustained conflict must surface as the typed contended refusal")
	var frameworkErr *theorydbErrors.TransactionError
	assert.False(t, errors.As(err, &frameworkErr),
		"the contended refusal must not leak the framework's transaction error")
}

// repro_TT_ISR_CREATION/conflict_escalation_guard: a cancellation that does not
// mean contention propagates as itself, so a stuck service is never reported as
// a normal capacity refusal.
func TestReproISRCreationConflictEscalationGuard(t *testing.T) {
	h := newConflictHarness(t, 3, 2)
	h.fake.QueueTransactionCancellation([]types.CancellationReason{
		{Code: new("ValidationError"), Message: new("malformed update expression")},
	})

	_, err := h.store.Acquire(context.Background(), isrcreation.AcquireInput{
		CacheKey: "/products/red?color=red",
		OwnerID:  "worker-a",
	})

	require.Error(t, err)
	assert.NotEqual(t, isrcreation.CodeContended, isrcreation.ErrorCode(err),
		"a non-conflict cancellation must not be reported as contention")
	var frameworkErr *theorydbErrors.TransactionError
	require.True(t, errors.As(err, &frameworkErr),
		"the service failure must propagate as the framework's typed transaction error")
	assert.ErrorIs(t, err, theorydbErrors.ErrTransactionFailed)
}

// repro_TT_ISR_CREATION/typed_refusal_needs_no_write: an ordinary typed refusal
// is decided from the read. It does not attempt a transaction, so it cannot be
// re-classified as contention by anything the transaction layer reports.
func TestReproISRCreationTypedRefusalNeedsNoWrite(t *testing.T) {
	ctx := context.Background()
	h := newConflictHarness(t, 1, 2)

	// Fill the cap through the store, then let another instance hold the entry.
	_, err := h.store.Acquire(ctx, isrcreation.AcquireInput{
		CacheKey: "/products/red?color=red",
		OwnerID:  "worker-a",
	})
	require.NoError(t, err)

	// From here on every transaction the store attempts would be canceled for a
	// conflict. A refusal must not need one.
	h.fake.QueueTransactionCancellation([]types.CancellationReason{
		{Code: new("TransactionConflict"), Message: new("transaction conflict")},
	})
	writtenBefore := h.fake.written()

	_, err = h.store.Acquire(ctx, isrcreation.AcquireInput{
		CacheKey: "/products/green?color=green",
		OwnerID:  "worker-b",
	})

	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeCapacityExceeded, isrcreation.ErrorCode(err),
		"the capacity refusal keeps its own identity")
	assert.Equal(t, writtenBefore, h.fake.written(),
		"a capacity refusal performs no lease, commit or write")
}

// goConflictClass maps one neutral fixture class onto the Go error identity that
// carries it, so the fixture column and the repro controls assert the same table.
func goConflictClass(class string) (error, bool) {
	switch class {
	case "condition_failed":
		return theorydbErrors.ErrConditionFailed, true
	case "transaction_conflict":
		return theorydbErrors.ErrTransactionConflict, true
	case "throttled":
		return theorydbErrors.ErrThrottled, true
	case "transaction_failed":
		return theorydbErrors.ErrTransactionFailed, true
	case "item_not_found":
		return theorydbErrors.ErrItemNotFound, true
	case "unknown_error":
		return errors.New("transport closed"), true
	default:
		return nil, false
	}
}

// repro_TT_ISR_CREATION/conflict_classification: the shared, language-neutral
// classes map onto exactly the retry set and nothing else.
func TestReproISRCreationConflictClassification(t *testing.T) {
	retry := map[string]bool{
		"condition_failed":     true,
		"transaction_conflict": true,
		"throttled":            false,
		"transaction_failed":   false,
		"item_not_found":       false,
		"unknown_error":        false,
	}
	for class, want := range retry {
		t.Run(class, func(t *testing.T) {
			err, ok := goConflictClass(class)
			require.True(t, ok)
			assert.Equal(t, want, isrcreation.LostAttempt(err))
		})
	}

	// A wrapped conflict is still a conflict: the framework nests the classified
	// error inside a TransactionError.
	wrapped := &theorydbErrors.TransactionError{Err: theorydbErrors.ErrTransactionConflict}
	assert.True(t, isrcreation.LostAttempt(wrapped))
	assert.False(t, isrcreation.LostAttempt(nil))
}
