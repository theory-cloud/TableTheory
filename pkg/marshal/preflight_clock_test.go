package marshal_test

import (
	"errors"
	"testing"
	"time"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"

	customerrors "github.com/theory-cloud/tabletheory/v7/pkg/errors"
	"github.com/theory-cloud/tabletheory/v7/pkg/marshal"
)

const clockTaskFixed = "2026-01-02T03:04:05.123456789Z"

func staticClock(t *testing.T, value string) func() time.Time {
	t.Helper()
	stamp := parseLifecycleStamp(t, value)
	return func() time.Time { return stamp }
}

// TestMarshalItemForWriterPathWithOptionsMatchesFixedClockWriters pins the
// truthful half of the lifecycle claim: when the preflight is given the clock
// the writer read, both answers byte-equal the captured payloads.
func TestMarshalItemForWriterPathWithOptionsMatchesFixedClockWriters(t *testing.T) {
	metadata := preflightMetadata(t, newLifecycleClocksItem())
	capturedPut := captureLifecyclePut(t, &lifecycleClock{stamps: []time.Time{parseLifecycleStamp(t, clockTaskFixed)}})
	capturedTransact := captureLifecycleTransact(t, &lifecycleClock{stamps: []time.Time{parseLifecycleStamp(t, clockTaskFixed)}})

	gotPut, err := marshal.MarshalItemForWriterPathWithOptions(
		newLifecycleClocksItem(), metadata, marshal.ItemWriterPathPut,
		marshal.PreflightOptions{Now: staticClock(t, clockTaskFixed)},
	)
	require.NoError(t, err)
	assert.Equal(t, capturedPut, gotPut, "a put preflight with the writer's clock must byte-equal the capture")

	// The transactional writer stamps the same managed lifecycle fields, so its
	// preflight needs the same clock to make the same claim.
	gotTransact, err := marshal.MarshalItemForWriterPathWithOptions(
		newLifecycleClocksItem(), metadata, marshal.ItemWriterPathTransactWrite,
		marshal.PreflightOptions{Now: staticClock(t, clockTaskFixed)},
	)
	require.NoError(t, err)
	assert.Equal(t, capturedTransact, gotTransact,
		"a transactional preflight with the writer's clock must byte-equal the capture")
}

// TestMarshalItemForWriterPathRefusesLifecycleModelWithoutClock is the negative
// control: without the writer's clock the equality claim cannot be supported, so
// the preflight must fail closed instead of returning a payload that will not
// match what the writer stores.
func TestMarshalItemForWriterPathRefusesLifecycleModelWithoutClock(t *testing.T) {
	metadata := preflightMetadata(t, newLifecycleClocksItem())

	_, err := marshal.MarshalItemForWriterPath(newLifecycleClocksItem(), metadata, marshal.ItemWriterPathPut)
	require.Error(t, err)
	assert.True(t, errors.Is(err, customerrors.ErrUnsupportedType), "the refusal must be a typed unsupported error: %v", err)

	_, err = marshal.MarshalItemForWriterPathWithOptions(
		newLifecycleClocksItem(), metadata, marshal.ItemWriterPathPut, marshal.PreflightOptions{},
	)
	require.Error(t, err)
	assert.True(t, errors.Is(err, customerrors.ErrUnsupportedType))

	// The transactional path stamps the same fields, so it is refused on the same
	// terms rather than answering with a payload that will not match.
	_, err = marshal.MarshalItemForWriterPath(newLifecycleClocksItem(), metadata, marshal.ItemWriterPathTransactWrite)
	require.Error(t, err)
	assert.True(t, errors.Is(err, customerrors.ErrUnsupportedType))
}

// TestMarshalItemForWriterPathWithClockIsStillAClockComparison shows that the
// option is not a permission flag: a clock the writer did not read produces a
// different payload, which is why an advancing or missing clock cannot support
// the claim.
func TestMarshalItemForWriterPathWithClockIsStillAClockComparison(t *testing.T) {
	metadata := preflightMetadata(t, newLifecycleClocksItem())
	capturedPut := captureLifecyclePut(t, &lifecycleClock{stamps: []time.Time{parseLifecycleStamp(t, clockTaskFixed)}})

	gotPut, err := marshal.MarshalItemForWriterPathWithOptions(
		newLifecycleClocksItem(), metadata, marshal.ItemWriterPathPut,
		marshal.PreflightOptions{Now: staticClock(t, "2026-01-02T03:04:06.000000002Z")},
	)
	require.NoError(t, err)
	assert.NotEqual(t, capturedPut, gotPut,
		"a preflight must report the bytes its own clock produces, not claim a match it cannot support")
}

// TestMarshalItemForWriterPathTransactWriteKeepsACarriedCreationTime proves the
// transactional preflight applies the writer's whole lifecycle rule, not just the
// clock: a value that supplies its own creation time stores it verbatim.
func TestMarshalItemForWriterPathTransactWriteKeepsACarriedCreationTime(t *testing.T) {
	metadata := preflightMetadata(t, newLifecycleClocksItem())
	carried := parseLifecycleStamp(t, "2020-05-06T07:08:09.101112131Z")

	value := newLifecycleClocksItem()
	value.CreatedAt = carried

	item, err := marshal.MarshalItemForWriterPathWithOptions(
		value, metadata, marshal.ItemWriterPathTransactWrite,
		marshal.PreflightOptions{Now: staticClock(t, clockTaskFixed)},
	)
	require.NoError(t, err)

	stored, ok := item["createdAt"].(*types.AttributeValueMemberS)
	require.True(t, ok, "the preflight must render the creation time as a string")
	assert.Equal(t, carried.Format(time.RFC3339Nano), stored.Value,
		"a value that supplies its own creation time is stored verbatim")

	update, ok := item["updatedAt"].(*types.AttributeValueMemberS)
	require.True(t, ok)
	assert.Equal(t, clockTaskFixed, update.Value,
		"the update time takes the writer's clock even when the creation time is carried")
}

// TestMarshalItemForWriterPathTransactWriteReportsAModelItCannotRead is the
// negative control for the lifecycle stamp: a model the metadata does not
// describe is reported rather than dereferenced.
func TestMarshalItemForWriterPathTransactWriteReportsAModelItCannotRead(t *testing.T) {
	metadata := preflightMetadata(t, newLifecycleClocksItem())

	_, err := marshal.MarshalItemForWriterPathWithOptions(
		42, metadata, marshal.ItemWriterPathTransactWrite,
		marshal.PreflightOptions{Now: staticClock(t, clockTaskFixed)},
	)
	require.Error(t, err)
}
