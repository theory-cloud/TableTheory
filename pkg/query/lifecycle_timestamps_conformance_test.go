package query_test

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	"gopkg.in/yaml.v3"

	tabletheory "github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// lifecycleTimestampsPath is the shared managed-timestamp table the Go,
// TypeScript and Python suites all consume. It sits beside the nil/empty and
// lifecycle-clock tables so one file states the semantics for every runtime.
const lifecycleTimestampsPath = "../../contract-tests/serialization/lifecycle-timestamps.yml"

//nolint:govet // Field order mirrors the shared YAML document so the fixture is readable beside the table.
type lifecycleTimestampsFixture struct {
	Name         string                       `yaml:"name"`
	Runtimes     []string                     `yaml:"runtimes"`
	Stamps       map[string]string            `yaml:"stamps"`
	Expectations []string                     `yaml:"expectations"`
	Facts        map[string]map[string]string `yaml:"facts"`
}

// managedTimestampsItem opts in with the explicit tags. Nothing here is
// inferred from a field name.
//
//nolint:govet // Field order mirrors the production model shape.
type managedTimestampsItem struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Nickname  string    `theorydb:"attr:nickname,omitempty" json:"nickname,omitempty"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
}

func (managedTimestampsItem) TableName() string { return "lifecycle_timestamps" }

// ownedCreatedAtItem owns a column that is *named* like a managed timestamp and
// is deliberately not opted in. The runtime must never invent a value for it.
//
//nolint:govet // Field order mirrors the production model shape.
type ownedCreatedAtItem struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	CreatedAt time.Time `theorydb:"attr:createdAt" json:"createdAt"`
}

func (ownedCreatedAtItem) TableName() string { return "lifecycle_timestamps_owned" }

// advancingClock hands out the fixture stamps in order, one read per write, so
// the suite can tell a preserved creation time from a restamped one.
type advancingClock struct {
	stamps []time.Time
	reads  int
}

func (c *advancingClock) Now() time.Time {
	index := c.reads
	if index >= len(c.stamps) {
		index = len(c.stamps) - 1
	}
	c.reads++
	return c.stamps[index]
}

func loadLifecycleTimestamps(t *testing.T) lifecycleTimestampsFixture {
	t.Helper()
	raw, err := os.ReadFile(filepath.FromSlash(lifecycleTimestampsPath))
	require.NoError(t, err, "the shared managed-timestamp table must exist at %s", lifecycleTimestampsPath)

	var fixture lifecycleTimestampsFixture
	require.NoError(t, yaml.Unmarshal(raw, &fixture))
	require.NotEmpty(t, fixture.Facts)
	return fixture
}

func lifecycleTimestampsClock(t *testing.T, fixture lifecycleTimestampsFixture) *advancingClock {
	t.Helper()
	parse := func(name string) time.Time {
		value, ok := fixture.Stamps[name]
		require.True(t, ok, "fixture stamp %q must exist", name)
		parsed, err := time.Parse(time.RFC3339Nano, value)
		require.NoError(t, err, "fixture stamp %q must parse", name)
		return parsed
	}
	return &advancingClock{stamps: []time.Time{
		parse("advancing_first"),
		parse("advancing_second"),
		parse("advancing_third"),
	}}
}

// lifecycleTimestampsToken names a stored timestamp in the fixture's vocabulary
// instead of comparing against a value the test invented.
func lifecycleTimestampsToken(av types.AttributeValue, previous string, stamps map[string]string) string {
	text, ok := av.(*types.AttributeValueMemberS)
	if !ok {
		return "absent"
	}
	for token, value := range map[string]string{
		"stamp_first":     stamps["advancing_first"],
		"stamp_second":    stamps["advancing_second"],
		"caller_supplied": stamps["caller_supplied"],
	} {
		if text.Value == value {
			return token
		}
	}
	if previous != "" && text.Value != previous {
		return "moved_on"
	}
	return "unrecognized"
}

// TestSharedLifecycleTimestampsTableGoColumn asserts the Go column of the shared
// managed-timestamp table through a real writer round trip: put, read back, put
// again, then update.
//
// Every fact must be pinned for go, so a dropped or renamed fact fails the suite
// instead of silently shrinking the contract.
func TestSharedLifecycleTimestampsTableGoColumn(t *testing.T) {
	fixture := loadLifecycleTimestamps(t)

	require.Contains(t, fixture.Runtimes, "go")
	for _, expectation := range []string{"stamp_first", "stamp_second", "caller_supplied", "moved_on"} {
		require.Contains(t, fixture.Expectations, expectation)
	}

	want := func(fact string) string {
		t.Helper()
		column, ok := fixture.Facts[fact]
		require.True(t, ok, "the shared table must declare fact %q", fact)
		value, ok := column["go"]
		require.True(t, ok, "fact %q declares no go expectation", fact)
		return value
	}

	clock := lifecycleTimestampsClock(t, fixture)
	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: clock.Now}, fake)
	require.NoError(t, err)

	key := func(item string) map[string]string { return map[string]string{"PK": item, "SK": "STATE"} }
	stored := func(table, attribute string) types.AttributeValue {
		t.Helper()
		items := fake.Items(table)
		require.Len(t, items, 1, "the fake must have stored exactly one item in %s", table)
		return items[0][attribute]
	}

	t.Run("created_at_written_once_and_updated_at_advances", func(t *testing.T) {
		keys := key("TIMESTAMP#1")

		// The first write of a fresh item is its creation: both managed fields
		// come from the one clock read this write makes.
		require.NoError(t, db.Model(&managedTimestampsItem{PK: keys["PK"], SK: keys["SK"], Nickname: "v0"}).CreateOrUpdate())
		assert.Equal(t, want("created_at_after_first_put"),
			lifecycleTimestampsToken(stored("lifecycle_timestamps", "createdAt"), "", fixture.Stamps),
			"createdAt stored by the creating write")
		assert.Equal(t, want("updated_at_after_first_put"),
			lifecycleTimestampsToken(stored("lifecycle_timestamps", "updatedAt"), "", fixture.Stamps),
			"updatedAt stored by the creating write")

		// Read the item back — this is the value a caller holds before writing
		// again.
		var loaded managedTimestampsItem
		require.NoError(t, db.Model(&managedTimestampsItem{PK: keys["PK"], SK: keys["SK"]}).Where("PK", "=", keys["PK"]).Where("SK", "=", keys["SK"]).First(&loaded))
		require.False(t, loaded.CreatedAt.IsZero(), "the read must return the stored creation time")

		// The second write carries that creation time. It must survive.
		loaded.Nickname = "v1"
		require.NoError(t, db.Model(&loaded).CreateOrUpdate())
		firstCreation := lifecycleTimestampsToken(stored("lifecycle_timestamps", "createdAt"), "", fixture.Stamps)
		assert.Equal(t, want("created_at_after_second_put"), firstCreation,
			"createdAt after the second write must still be the creation time")
		assert.Equal(t, want("updated_at_after_second_put"),
			lifecycleTimestampsToken(stored("lifecycle_timestamps", "updatedAt"), "", fixture.Stamps),
			"updatedAt must advance on the second write")

		// An update advances the update time and leaves the creation time alone.
		loaded.Nickname = "v2"
		require.NoError(t, db.Model(&loaded).Update("nickname"))
		assert.Equal(t, want("created_at_after_update"),
			lifecycleTimestampsToken(stored("lifecycle_timestamps", "createdAt"), "", fixture.Stamps),
			"the update must not touch createdAt")
		assert.Equal(t, want("updated_at_after_update"),
			lifecycleTimestampsToken(stored("lifecycle_timestamps", "updatedAt"), fixture.Stamps["advancing_second"], fixture.Stamps),
			"the update must advance updatedAt")
	})

	t.Run("not_opted_in_timestamp_is_never_touched", func(t *testing.T) {
		callerSupplied, err := time.Parse(time.RFC3339Nano, fixture.Stamps["caller_supplied"])
		require.NoError(t, err)

		require.NoError(t, db.Model(&ownedCreatedAtItem{PK: "TIMESTAMP#2", SK: "STATE", CreatedAt: callerSupplied}).CreateOrUpdate())
		assert.Equal(t, want("not_opted_in_created_at_after_put"),
			lifecycleTimestampsToken(stored("lifecycle_timestamps_owned", "createdAt"), "", fixture.Stamps),
			"a column that was not opted in must store exactly what the model holds")

		var loaded ownedCreatedAtItem
		require.NoError(t, db.Model(&ownedCreatedAtItem{PK: "TIMESTAMP#2", SK: "STATE"}).Where("PK", "=", "TIMESTAMP#2").Where("SK", "=", "STATE").First(&loaded))
		assert.True(t, callerSupplied.Equal(loaded.CreatedAt),
			"the owning model reads its own value back unchanged")
	})
}

// managedTimestampsRepeatedItem is the same opted-in shape on a table of its
// own, so the same-value journey below observes exactly one stored item.
//
//nolint:govet // Field order mirrors the production model shape.
type managedTimestampsRepeatedItem struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	Nickname  string    `theorydb:"attr:nickname,omitempty" json:"nickname,omitempty"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
}

func (managedTimestampsRepeatedItem) TableName() string { return "lifecycle_timestamps_repeated" }

// TestSharedLifecycleTimestampsTableGoColumnSameValueRepeated asserts the Go
// column of the half of the managed-timestamp contract that pinned two writes of
// the *same model value*, with no read in between.
//
// A read-modify-write round trip passes even when a runtime restamps, because
// the caller hands the stored creation time back. The documented journey that
// does not: build a value, write it, write the same value again (a retry, or a
// later mutation), then update it. The creation time must not move.
func TestSharedLifecycleTimestampsTableGoColumnSameValueRepeated(t *testing.T) {
	fixture := loadLifecycleTimestamps(t)

	want := func(fact string) string {
		t.Helper()
		column, ok := fixture.Facts[fact]
		require.True(t, ok, "the shared table must declare fact %q", fact)
		value, ok := column["go"]
		require.True(t, ok, "fact %q declares no go expectation", fact)
		return value
	}

	clock := lifecycleTimestampsClock(t, fixture)
	fake := fakedb.New()
	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1", Now: clock.Now}, fake)
	require.NoError(t, err)

	stored := func(attribute string) types.AttributeValue {
		t.Helper()
		items := fake.Items("lifecycle_timestamps_repeated")
		require.Len(t, items, 1, "the fake must have stored exactly one item")
		return items[0][attribute]
	}

	value := &managedTimestampsRepeatedItem{PK: "TIMESTAMP#SAME", SK: "STATE", Nickname: "v0"}
	require.NoError(t, db.Model(value).CreateOrUpdate())

	// Reuse the value: no re-read, no re-supplied creation time.
	value.Nickname = "v1"
	require.NoError(t, db.Model(value).CreateOrUpdate())
	assert.Equal(t, want("created_at_after_same_value_second_put"),
		lifecycleTimestampsToken(stored("createdAt"), "", fixture.Stamps),
		"createdAt after writing the same value twice must still be the creation time")
	assert.Equal(t, want("updated_at_after_same_value_second_put"),
		lifecycleTimestampsToken(stored("updatedAt"), "", fixture.Stamps),
		"updatedAt must advance on the second write of the same value")

	// And an update leaves the creation time alone.
	value.Nickname = "v2"
	require.NoError(t, db.Model(value).Update("nickname"))
	assert.Equal(t, want("created_at_after_same_value_update"),
		lifecycleTimestampsToken(stored("createdAt"), "", fixture.Stamps),
		"the update must not touch createdAt")
	assert.Equal(t, want("updated_at_after_update"),
		lifecycleTimestampsToken(stored("updatedAt"), fixture.Stamps["advancing_second"], fixture.Stamps),
		"the update must advance updatedAt")
}
