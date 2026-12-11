package main

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	theorydbErrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
)

// recordingTransactionWriter models DynamoDB TransactWriteItems: every
// operation belongs to one transaction that commits in full or not at all.
type recordingTransactionWriter struct {
	builder   *recordingTransactionBuilder
	failNext  error
	committed []string
}

func (w *recordingTransactionWriter) TransactWrite(_ context.Context, fn func(core.TransactionBuilder) error) error {
	if w.builder == nil {
		w.builder = &recordingTransactionBuilder{}
	}
	if err := fn(w.builder); err != nil {
		return err
	}
	if w.failNext != nil {
		return w.failNext
	}
	w.committed = append([]string(nil), w.builder.ops...)
	return nil
}

type recordingTransactionBuilder struct {
	ops []string
}

func (b *recordingTransactionBuilder) Put(any, ...core.TransactCondition) core.TransactionBuilder {
	b.ops = append(b.ops, "put")
	return b
}

func (b *recordingTransactionBuilder) Create(any, ...core.TransactCondition) core.TransactionBuilder {
	b.ops = append(b.ops, "create")
	return b
}

func (b *recordingTransactionBuilder) Update(any, []string, ...core.TransactCondition) core.TransactionBuilder {
	b.ops = append(b.ops, "update")
	return b
}

func (b *recordingTransactionBuilder) UpdateWithBuilder(any, func(core.UpdateBuilder) error, ...core.TransactCondition) core.TransactionBuilder {
	b.ops = append(b.ops, "update_builder")
	return b
}

func (b *recordingTransactionBuilder) Delete(any, ...core.TransactCondition) core.TransactionBuilder {
	b.ops = append(b.ops, "delete")
	return b
}

func (b *recordingTransactionBuilder) ConditionCheck(any, ...core.TransactCondition) core.TransactionBuilder {
	b.ops = append(b.ops, "condition")
	return b
}

func (b *recordingTransactionBuilder) WithContext(context.Context) core.TransactionBuilder {
	return b
}

func (b *recordingTransactionBuilder) Execute() error { return nil }

func (b *recordingTransactionBuilder) ExecuteWithContext(context.Context) error { return nil }

func promoteCommand() PromoteCommand {
	return PromoteCommand{
		Service:         "service-a",
		ReleaseID:       "rel_002",
		PreviousRelease: "rel_001",
		Actor:           "operator@example.com",
		ExpectedVersion: 7,
		ObservedAt:      time.Date(2026, 4, 24, 19, 0, 0, 0, time.UTC),
	}
}

func TestPromoteReleaseCommitsActualEventAndOutboxInOneTransaction(t *testing.T) {
	writer := &recordingTransactionWriter{}

	require.NoError(t, promoteRelease(context.Background(), writer, promoteCommand()))
	require.Equal(t, []string{"update_builder", "create", "create"}, writer.committed)
}

func TestPromoteReleaseInjectedFailureLeavesNoPartialState(t *testing.T) {
	writer := &recordingTransactionWriter{failNext: errors.New("TransactionCanceledException")}

	require.Error(t, promoteRelease(context.Background(), writer, promoteCommand()))
	require.Empty(t, writer.committed)
}

// Scan row 41 (commit:1a19a9c9): the example's stale retry replayed the original
// command, so the immutable event and outbox rows carried `attribute_not_exists`
// conditions of their own. `TransactWriteItems` cancels on any failed condition, so
// the retry failed on the duplicate rows, and `err == nil` could never notice if the
// version condition were deleted: the stale-version assertion was masked by rows
// that were already there.
//
// The assertion now names the cancellation reason: operation 0 (the actual-state
// update) is the only one whose failure proves the optimistic lock is live.
func TestReproROW41StaleRejectionIsAttributedToTheVersionCondition(t *testing.T) {
	conditionFailed := func(reasons ...theorydbErrors.CancellationReason) error {
		return &theorydbErrors.TransactionError{
			Err:       theorydbErrors.ErrConditionFailed,
			Operation: "transact write",
			Reasons:   reasons,
		}
	}

	// The version update failed: this is the only disposition that proves the lock.
	require.True(t, staleVersionRejected(conditionFailed(
		theorydbErrors.CancellationReason{Index: 0, Code: "ConditionalCheckFailed"},
		theorydbErrors.CancellationReason{Index: 1, Code: "None"},
		theorydbErrors.CancellationReason{Index: 2, Code: "None"},
	)), "a failing version condition must be accepted as the stale rejection")

	// Only the immutable rows failed, which is what a reused event/outbox key looks
	// like. Accepting this is exactly the masking the row records.
	require.False(t, staleVersionRejected(conditionFailed(
		theorydbErrors.CancellationReason{Index: 0, Code: "None"},
		theorydbErrors.CancellationReason{Index: 1, Code: "ConditionalCheckFailed"},
		theorydbErrors.CancellationReason{Index: 2, Code: "ConditionalCheckFailed"},
	)), "a duplicate-row cancellation must not be read as a version conflict")

	// A success is not a rejection.
	require.False(t, staleVersionRejected(nil), "a successful write is not a stale rejection")
}
