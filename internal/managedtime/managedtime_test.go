package managedtime_test

import (
	"testing"
	"time"

	"github.com/stretchr/testify/assert"

	"github.com/theory-cloud/tabletheory/v7/internal/managedtime"
)

// The rule this package exists for: the value a managed write stores is the UTC
// spelling of the instant, so the text of an instant never depends on the zone of
// the host or of the clock that produced it.

func TestNowUsesTheWallClockInUTC(t *testing.T) {
	original := time.Local
	time.Local = time.FixedZone("TEST+02", 2*60*60)
	t.Cleanup(func() { time.Local = original })

	stamp := managedtime.Now(nil)
	assert.Equal(t, time.UTC, stamp.Location(), "the wall clock must be read in UTC")
	assert.WithinDuration(t, time.Now(), stamp, time.Minute)
}

func TestNowKeepsTheClockInstantAndDropsItsZone(t *testing.T) {
	zone := time.FixedZone("TEST+02", 2*60*60)
	injected := time.Date(2026, 1, 2, 5, 4, 5, 123456789, zone)

	stamp := managedtime.Now(func() time.Time { return injected })
	assert.Equal(t, time.UTC, stamp.Location(), "an injected clock supplies an instant, not a spelling")
	assert.True(t, stamp.Equal(injected), "the instant must be preserved exactly")
	assert.Equal(t, "2026-01-02T03:04:05.123456789Z", stamp.Format(time.RFC3339Nano))
}

func TestUTCRespellingsOneInstantOneWay(t *testing.T) {
	instant := time.Date(2026, 1, 2, 3, 4, 5, 123456789, time.UTC)
	for _, zone := range []*time.Location{
		time.UTC,
		time.FixedZone("TEST+02", 2*60*60),
		time.FixedZone("TEST-0700", -7*60*60),
	} {
		assert.Equal(t, "2026-01-02T03:04:05.123456789Z",
			managedtime.UTC(instant.In(zone)).Format(time.RFC3339Nano),
			"the same instant must spell the same way in every zone")
	}
}
