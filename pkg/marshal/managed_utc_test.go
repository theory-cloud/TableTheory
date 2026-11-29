package marshal_test

import (
	"strings"
	"testing"
	"time"

	"github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/marshal"
	"github.com/theory-cloud/tabletheory/v7/pkg/model"
	pkgTypes "github.com/theory-cloud/tabletheory/v7/pkg/types"
)

// The serializer half of the "managed timestamps are written in UTC" rule in
// contract-tests/serialization/lifecycle-clocks.yml. The marshaler and the item
// preflight both render a managed lifecycle attribute, and both must render the
// UTC text of the instant: a DynamoDB string condition over a managed timestamp
// then compares instants instead of the zone of whichever host wrote the value.

// nonUTCMarshalHost makes this process look like a host whose local zone is two
// hours east of UTC. Lambda and CI run in UTC, where a zone-dependent writer
// looks correct.
func nonUTCMarshalHost(t *testing.T) {
	t.Helper()
	original := time.Local
	time.Local = time.FixedZone("TEST+02", 2*60*60)
	t.Cleanup(func() { time.Local = original })
}

// utcMarshalRecord opts in to both managed lifecycle roles.
//
//nolint:govet // Field order mirrors the production model shape.
type utcMarshalRecord struct {
	PK        string    `theorydb:"pk,attr:PK" json:"PK"`
	SK        string    `theorydb:"sk,attr:SK" json:"SK"`
	CreatedAt time.Time `theorydb:"created_at,attr:createdAt" json:"createdAt"`
	UpdatedAt time.Time `theorydb:"updated_at,attr:updatedAt" json:"updatedAt"`
}

func (utcMarshalRecord) TableName() string { return "utc_marshal_record" }

func utcMarshalMetadata(t *testing.T) *model.Metadata {
	t.Helper()
	registry := model.NewRegistry()
	require.NoError(t, registry.Register(&utcMarshalRecord{}))
	metadata, err := registry.GetMetadata(&utcMarshalRecord{})
	require.NoError(t, err)
	return metadata
}

// assertMarshalUTCSpelled asserts that the stored text is the UTC spelling of
// its own instant.
func assertMarshalUTCSpelled(t *testing.T, attribute string, av types.AttributeValue) {
	t.Helper()
	text, ok := av.(*types.AttributeValueMemberS)
	require.True(t, ok, "%s must be stored as a string", attribute)
	assert.True(t, strings.HasSuffix(text.Value, "Z"),
		"%s must be stored in UTC, not in the host zone: %s", attribute, text.Value)
	parsed, err := time.Parse(time.RFC3339Nano, text.Value)
	require.NoError(t, err, "%s must be an RFC3339Nano instant", attribute)
	assert.Equal(t, parsed.UTC().Format(time.RFC3339Nano), text.Value,
		"%s must be spelled in UTC", attribute)
}

func TestMarshalerWritesManagedTimestampsInUTCOffANonUTCHost(t *testing.T) {
	nonUTCMarshalHost(t)
	metadata := utcMarshalMetadata(t)
	item := &utcMarshalRecord{PK: "UTC#M1", SK: "STATE"}

	for name, item2 := range map[string]func() (map[string]types.AttributeValue, error){
		"unsafe": func() (map[string]types.AttributeValue, error) {
			return marshal.New(pkgTypes.NewConverter()).MarshalItem(item, metadata)
		},
		"safe": func() (map[string]types.AttributeValue, error) {
			return marshal.NewSafeMarshaler().MarshalItem(item, metadata)
		},
	} {
		t.Run(name, func(t *testing.T) {
			marshaled, err := item2()
			require.NoError(t, err)
			assertMarshalUTCSpelled(t, "createdAt", marshaled["createdAt"])
			assertMarshalUTCSpelled(t, "updatedAt", marshaled["updatedAt"])
			assert.Equal(t, marshaled["createdAt"], marshaled["updatedAt"],
				"one write stamps both managed fields from one clock read")
		})
	}
}

func TestPreflightWritesManagedTimestampsInUTCOffTheWriterClock(t *testing.T) {
	nonUTCMarshalHost(t)
	metadata := utcMarshalMetadata(t)
	item := &utcMarshalRecord{PK: "UTC#M2", SK: "STATE"}

	// The preflight predicts the bytes a transactional write stores, so it must
	// predict the UTC spelling of the instant the writer's clock names. The
	// clock here names its instants in a +02:00 zone.
	zone := time.FixedZone("TEST+02", 2*60*60)
	stamp := time.Date(2026, 1, 2, 5, 4, 5, 123456789, zone)

	marshaled, err := marshal.MarshalItemForWriterPathWithOptions(
		item, metadata, marshal.ItemWriterPathTransactWrite,
		marshal.PreflightOptions{Now: func() time.Time { return stamp }},
	)
	require.NoError(t, err)
	assert.Equal(t, "2026-01-02T03:04:05.123456789Z", storedMarshalString(t, marshaled, "createdAt"),
		"the preflight must predict the UTC text the writer stores")
	assert.Equal(t, "2026-01-02T03:04:05.123456789Z", storedMarshalString(t, marshaled, "updatedAt"),
		"the preflight must predict the UTC text the writer stores")
}

func storedMarshalString(t *testing.T, item map[string]types.AttributeValue, attribute string) string {
	t.Helper()
	value, ok := item[attribute].(*types.AttributeValueMemberS)
	require.True(t, ok, "%s must be stored as a string", attribute)
	return value.Value
}
