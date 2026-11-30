package transaction_test

import (
	"context"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// The transactional half of the "managed timestamps are written in UTC" rule in
// contract-tests/serialization/lifecycle-clocks.yml. A transaction stamps from
// two places — the put clock and the update assignment — and both must store the
// UTC text of the instant, so a condition over a managed timestamp compares
// instants rather than host time zones.

// nonUTCTransactionHost makes this process look like a host whose local zone is
// two hours east of UTC. Lambda and CI run in UTC, where a zone-dependent
// writer looks correct.
func nonUTCTransactionHost(t *testing.T) {
	t.Helper()
	original := time.Local
	time.Local = time.FixedZone("TEST+02", 2*60*60)
	t.Cleanup(func() { time.Local = original })
}

// utcTransactionRecord is the opted-in model these journeys write.
//
//nolint:govet // Field order mirrors the production model shape.
type utcTransactionRecord struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Value     string    `theorydb:"attr:value,omitempty" json:"value,omitempty"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
}

func (utcTransactionRecord) TableName() string { return "utc_transaction_record" }

func storedTransactionManaged(t *testing.T, fake *fakedb.Fake, attribute string) string {
	t.Helper()
	items := fake.Items("utc_transaction_record")
	require.Len(t, items, 1, "the fake must have stored exactly one item")
	value, ok := items[0][attribute].(*types.AttributeValueMemberS)
	require.True(t, ok, "%s must be stored as a string", attribute)
	return value.Value
}

// assertTransactionUTCSpelled asserts that the stored text is the UTC spelling
// of its own instant: re-spelling the instant in UTC must reproduce the text.
func assertTransactionUTCSpelled(t *testing.T, attribute, text string) time.Time {
	t.Helper()
	parsed, err := time.Parse(time.RFC3339Nano, text)
	require.NoError(t, err, "%s must be an RFC3339Nano instant, got %q", attribute, text)
	assert.Equal(t, parsed.UTC().Format(time.RFC3339Nano), text,
		"%s must be stored in UTC so the text depends on the instant, not on the zone", attribute)
	return parsed
}

func TestTransactionManagedTimestampsAreWrittenInUTCOffANonUTCHost(t *testing.T) {
	nonUTCTransactionHost(t)

	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fake)
	require.NoError(t, err)
	ctx := context.Background()

	require.NoError(t, db.Transact().WithContext(ctx).
		Put(&utcTransactionRecord{PK: "UTC#T1", SK: "STATE", Value: "v0"}).Execute())
	created := storedTransactionManaged(t, fake, "createdAt")
	updated := storedTransactionManaged(t, fake, "updatedAt")
	assertTransactionUTCSpelled(t, "createdAt", created)
	assertTransactionUTCSpelled(t, "updatedAt", updated)
	assert.Equal(t, created, updated, "one transactional write stamps both fields from one clock read")

	// The update assignment is the second place a transaction stamps; it must
	// stay in the one spelling too.
	time.Sleep(2 * time.Millisecond)
	require.NoError(t, db.Transact().WithContext(ctx).
		Update(&utcTransactionRecord{PK: "UTC#T1", SK: "STATE", Value: "v1"}, []string{"Value"}).Execute())
	assert.Equal(t, created, storedTransactionManaged(t, fake, "createdAt"),
		"the transaction update must not touch the creation time")
	updatedAfter := storedTransactionManaged(t, fake, "updatedAt")
	assertTransactionUTCSpelled(t, "updatedAt after transaction update", updatedAfter)
	assert.NotEqual(t, updated, updatedAfter, "the transaction update must advance the update time")
}

// A caller-injected clock supplies the instant a managed write stamps; it must
// not supply the spelling. The clock below names its instants in a +02:00 zone,
// so a writer that stored the clock's zone would spell the same instant
// differently from a UTC writer.
func TestTransactionManagedTimestampsIgnoreTheClockZone(t *testing.T) {
	zone := time.FixedZone("TEST+02", 2*60*60)
	stamp := time.Date(2026, 1, 2, 5, 4, 5, 123456789, zone)
	wantText := "2026-01-02T03:04:05.123456789Z"

	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{
		Region: "us-east-1",
		Now:    func() time.Time { return stamp },
	}, fake)
	require.NoError(t, err)

	require.NoError(t, db.Transact().
		Put(&utcTransactionRecord{PK: "UTC#T2", SK: "STATE", Value: "v0"}).Execute())
	assert.Equal(t, wantText, storedTransactionManaged(t, fake, "createdAt"),
		"the creation time must store the instant the clock named, spelled in UTC")
	assert.Equal(t, wantText, storedTransactionManaged(t, fake, "updatedAt"),
		"the update time must store the instant the clock named, spelled in UTC")
}
