package query_test

import (
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// The Go side of the "managed timestamps are written in UTC" half of
// contract-tests/serialization/lifecycle-clocks.yml: the value a writer stores
// for an instant is the UTC text of that instant, so a DynamoDB string condition
// over a managed timestamp compares instants rather than host time zones.
//
// These journeys run the put and update writer paths of this runtime on a host
// whose local zone is not UTC, which is the only way a zone can reach a managed
// timestamp: the clock is read in the process zone, and RFC3339Nano renders that
// zone in the stored text.

// nonUTCHost makes this process look like a host whose local zone is two hours
// east of UTC for the duration of the test. Lambda and CI run with a UTC zone,
// so without this a zone-dependent writer looks correct there.
func nonUTCHost(t *testing.T) {
	t.Helper()
	original := time.Local
	time.Local = time.FixedZone("TEST+02", 2*60*60)
	t.Cleanup(func() { time.Local = original })
}

// utcManagedRecord opts in to both managed lifecycle roles.
//
//nolint:govet // Field order mirrors the production model shape.
type utcManagedRecord struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Value     string    `theorydb:"attr:value,omitempty" json:"value,omitempty"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
}

func (utcManagedRecord) TableName() string { return "utc_managed_record" }

// assertUTCSpelled asserts that a stored managed timestamp is the UTC text of
// its own instant: re-spelling the parsed instant in UTC must reproduce the
// stored text exactly. A value written in the host zone parses to the same
// instant and spells differently, so it fails here.
func assertUTCSpelled(t *testing.T, attribute, text string) {
	t.Helper()
	parsed, err := time.Parse(time.RFC3339Nano, text)
	require.NoError(t, err, "%s must be an RFC3339Nano instant, got %q", attribute, text)
	assert.Equal(t, parsed.UTC().Format(time.RFC3339Nano), text,
		"%s must be stored in UTC so the text depends on the instant, not on the host zone", attribute)
	assert.WithinDuration(t, time.Now(), parsed, time.Minute,
		"%s must be the instant this write happened at", attribute)
}

func storedManagedString(t *testing.T, fake *fakedb.Fake, attribute string) string {
	t.Helper()
	items := fake.Items("utc_managed_record")
	require.Len(t, items, 1, "the fake must have stored exactly one item")
	value, ok := items[0][attribute].(*types.AttributeValueMemberS)
	require.True(t, ok, "%s must be stored as a string", attribute)
	return value.Value
}

func TestManagedTimestampsAreWrittenInUTCOffANonUTCHost(t *testing.T) {
	nonUTCHost(t)

	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fake)
	require.NoError(t, err)

	require.NoError(t, db.Model(&utcManagedRecord{PK: "UTC#1", SK: "STATE", Value: "v0"}).CreateOrUpdate())
	created := storedManagedString(t, fake, "createdAt")
	updated := storedManagedString(t, fake, "updatedAt")
	assertUTCSpelled(t, "createdAt", created)
	assertUTCSpelled(t, "updatedAt", updated)
	assert.Equal(t, created, updated, "one write stamps both managed fields from one clock read")

	// The update path advances updated_at and leaves created_at alone; both must
	// stay in the one spelling.
	time.Sleep(2 * time.Millisecond)
	require.NoError(t, db.Model(&utcManagedRecord{PK: "UTC#1", SK: "STATE", Value: "v1"}).Update("value"))
	assert.Equal(t, created, storedManagedString(t, fake, "createdAt"),
		"the update must not touch the creation time")
	updatedAfter := storedManagedString(t, fake, "updatedAt")
	assertUTCSpelled(t, "updatedAt after update", updatedAfter)
	assert.NotEqual(t, updated, updatedAfter, "the update must advance the update time")
}
