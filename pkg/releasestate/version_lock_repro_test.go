package releasestate

import (
	"context"
	"testing"

	"github.com/stretchr/testify/require"
)

// This file holds the failing-first reproduction for TT-SCAN-VERSION-LOCK: a
// release-state transition must be optimistically locked, and a caller-named
// counter must never stand in for the model's tagged version field.

// transitionCustomCounterActual is a mutable actual row whose only counter is a
// plain field that carries no theorydb version role.
type transitionCustomCounterActual struct {
	PK            string `theorydb:"pk"`
	SK            string `theorydb:"sk"`
	Status        string
	CustomCounter int64
}

// TestReproVersionLockRequiresExpectedVersion proves a transition without an
// expected version is refused instead of running unconditionally.
func TestReproVersionLockRequiresExpectedVersion(t *testing.T) {
	writer := &fakeTransactionWriter{}
	actual := &transitionActual{PK: "RELEASE#service-a", SK: "ACTUAL"}
	event := &transitionEvent{PK: "RELEASE#service-a", SK: "EVENT#1"}

	err := TransitionAppendEvent(context.Background(), writer, TransitionAppendEventInput{
		Actual: actual,
		Event:  event,
		Set:    map[string]any{"Status": "active"},
	})
	require.Error(t, err,
		"a transition with no expected version must fail closed, not run unconditionally")
	require.False(t, writer.called,
		"a refused transition must not reach DynamoDB")
}

// TestReproVersionLockRejectsUntaggedCustomVersionField proves a caller cannot
// substitute a counter of its own naming for the model's version field: the
// condition would bind one attribute while the increment advanced another.
func TestReproVersionLockRejectsUntaggedCustomVersionField(t *testing.T) {
	expected := int64(3)
	writer := &fakeTransactionWriter{}
	actual := &transitionCustomCounterActual{PK: "RELEASE#service-a", SK: "ACTUAL", CustomCounter: 3}
	event := &transitionEvent{PK: "RELEASE#service-a", SK: "EVENT#1"}

	err := TransitionAppendEvent(context.Background(), writer, TransitionAppendEventInput{
		Actual:          actual,
		Event:           event,
		Set:             map[string]any{"Status": "active"},
		ExpectedVersion: &expected,
		VersionField:    "CustomCounter",
	})
	require.Error(t, err,
		"a version field that the model does not tag as its version must be refused")
	require.False(t, writer.called,
		"a refused transition must not reach DynamoDB")
}
