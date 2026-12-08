package isrcreation_test

import (
	"errors"
	"fmt"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/pkg/isrcreation"
)

func acquireRequest(capacity int64) isrcreation.AcquireRequest {
	return isrcreation.AcquireRequest{
		OwnerID:              "worker-a",
		NowUnix:              2_000,
		LeaseDurationSeconds: 30,
		CapacityLimit:        capacity,
	}
}

func budget(active, capacity int64) *isrcreation.BudgetRow {
	return &isrcreation.BudgetRow{
		SchemaVersion: isrcreation.SchemaVersion,
		CapacityLimit: capacity,
		ActiveEntries: active,
	}
}

func leasedEntry(owner string, expiresAt int64) *isrcreation.EntryRow {
	return &isrcreation.EntryRow{
		SchemaVersion:  isrcreation.SchemaVersion,
		CreationState:  isrcreation.StateLeased,
		OwnerID:        owner,
		LeaseToken:     "token-" + owner,
		LeaseExpiresAt: expiresAt,
	}
}

func freshEntry(freshUntil int64) *isrcreation.EntryRow {
	return &isrcreation.EntryRow{
		SchemaVersion:  isrcreation.SchemaVersion,
		CreationState:  isrcreation.StateFresh,
		OwnerID:        "worker-a",
		LeaseToken:     "token-worker-a",
		LeaseExpiresAt: 1_500,
		FreshUntil:     freshUntil,
		GeneratedAt:    1_400,
		HTMLPointer:    "s3://bucket/page.html",
	}
}

func TestDecideContract(t *testing.T) {
	cases := []struct {
		name     string
		snapshot isrcreation.Snapshot
		expect   isrcreation.Decision
	}{
		{
			name:     "no budget and no entry admits and asks for the budget row",
			snapshot: isrcreation.Snapshot{},
			expect: isrcreation.Decision{
				Kind:         isrcreation.KindAdmitNew,
				TokenSource:  isrcreation.TokenSourceNew,
				CreateBudget: true,
			},
		},
		{
			name:     "budget below the cap with no entry admits a counted entry",
			snapshot: isrcreation.Snapshot{Budget: budget(1, 3)},
			expect:   isrcreation.Decision{Kind: isrcreation.KindAdmitNew, TokenSource: isrcreation.TokenSourceNew},
		},
		{
			name:     "budget at the cap with no entry is the typed capacity refusal",
			snapshot: isrcreation.Snapshot{Budget: budget(3, 3)},
			expect:   isrcreation.Decision{Kind: isrcreation.KindRefuse, Code: isrcreation.CodeCapacityExceeded},
		},
		{
			name:     "a fresh entry is served without a lease or a write",
			snapshot: isrcreation.Snapshot{Budget: budget(3, 3), Entry: freshEntry(2_100)},
			expect:   isrcreation.Decision{Kind: isrcreation.KindRefuse, Code: isrcreation.CodeAlreadyFresh},
		},
		{
			name:     "a stale entry is taken over even at the cap",
			snapshot: isrcreation.Snapshot{Budget: budget(3, 3), Entry: freshEntry(1_900)},
			expect:   isrcreation.Decision{Kind: isrcreation.KindAdmitTakeover, TokenSource: isrcreation.TokenSourceNew},
		},
		{
			name:     "a live lease held by another owner is not stolen",
			snapshot: isrcreation.Snapshot{Budget: budget(1, 3), Entry: leasedEntry("worker-b", 2_100)},
			expect:   isrcreation.Decision{Kind: isrcreation.KindRefuse, Code: isrcreation.CodeLeaseHeld},
		},
		{
			name:     "a live lease held by the same owner is renewed with its token",
			snapshot: isrcreation.Snapshot{Budget: budget(1, 3), Entry: leasedEntry("worker-a", 2_100)},
			expect: isrcreation.Decision{
				Kind:          isrcreation.KindRenew,
				TokenSource:   isrcreation.TokenSourceExisting,
				ExistingToken: "token-worker-a",
			},
		},
		{
			name:     "an expired lease is taken over without a second slot",
			snapshot: isrcreation.Snapshot{Budget: budget(3, 3), Entry: leasedEntry("worker-b", 1_900)},
			expect:   isrcreation.Decision{Kind: isrcreation.KindAdmitTakeover, TokenSource: isrcreation.TokenSourceNew},
		},
	}

	for _, testCase := range cases {
		t.Run(testCase.name, func(t *testing.T) {
			got, err := isrcreation.Decide(acquireRequest(3), testCase.snapshot)
			require.NoError(t, err)
			assert.Equal(t, testCase.expect.Kind, got.Kind)
			assert.Equal(t, testCase.expect.Code, got.Code)
			assert.Equal(t, testCase.expect.TokenSource, got.TokenSource)
			assert.Equal(t, testCase.expect.ExistingToken, got.ExistingToken)
			assert.Equal(t, testCase.expect.CreateBudget, got.CreateBudget)
			if testCase.expect.Code == isrcreation.CodeAlreadyFresh {
				require.NotNil(t, got.Fresh, "the fresh refusal must carry the entry it serves")
				assert.Equal(t, "s3://bucket/page.html", got.Fresh.HTMLPointer)
				assert.Empty(t, got.Fresh.LeaseToken, "a committed entry exposes no lease")
			}
		})
	}
}

func TestDecideRefusesAForeignCapacity(t *testing.T) {
	// The stored budget is the fleet-wide authority: an instance configured with a
	// different cap must fail closed rather than enforce a second limit.
	_, err := isrcreation.Decide(acquireRequest(5), isrcreation.Snapshot{Budget: budget(1, 3)})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeCapacityConfigMismatch, isrcreation.ErrorCode(err))
}

func TestDecideFailsClosedOnUnknownSchema(t *testing.T) {
	unsupported := budget(0, 3)
	unsupported.SchemaVersion = "2"
	_, err := isrcreation.Decide(acquireRequest(3), isrcreation.Snapshot{Budget: unsupported})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeSchemaUnsupported, isrcreation.ErrorCode(err))

	entryUnsupported := leasedEntry("worker-a", 2_100)
	entryUnsupported.SchemaVersion = "9"
	_, err = isrcreation.Decide(acquireRequest(3), isrcreation.Snapshot{Entry: entryUnsupported})
	require.Error(t, err)
	assert.Equal(t, isrcreation.CodeSchemaUnsupported, isrcreation.ErrorCode(err))
}

func TestDecideTreatsAnAbsentSchemaVersionAsV1(t *testing.T) {
	legacy := budget(1, 3)
	legacy.SchemaVersion = ""
	decision, err := isrcreation.Decide(acquireRequest(3), isrcreation.Snapshot{Budget: legacy})
	require.NoError(t, err)
	assert.Equal(t, isrcreation.KindAdmitNew, decision.Kind)
}

func TestDecideRejectsMalformedRequests(t *testing.T) {
	base := acquireRequest(3)
	cases := map[string]isrcreation.AcquireRequest{
		"no owner":      {NowUnix: base.NowUnix, LeaseDurationSeconds: 30, CapacityLimit: 3},
		"no clock":      {OwnerID: "worker-a", LeaseDurationSeconds: 30, CapacityLimit: 3},
		"zero lease":    {OwnerID: "worker-a", NowUnix: base.NowUnix, CapacityLimit: 3},
		"zero capacity": {OwnerID: "worker-a", NowUnix: base.NowUnix, LeaseDurationSeconds: 30},
	}
	for name, request := range cases {
		t.Run(name, func(t *testing.T) {
			_, err := isrcreation.Decide(request, isrcreation.Snapshot{})
			require.Error(t, err)
			assert.Equal(t, isrcreation.CodeInvalidRequest, isrcreation.ErrorCode(err))
		})
	}
}

func TestReapableOnlyPastTheRowsOwnBoundary(t *testing.T) {
	now := int64(2_000)
	assert.True(t, isrcreation.Reapable(freshEntry(2_000), now))
	assert.True(t, isrcreation.Reapable(freshEntry(1_999), now))
	assert.False(t, isrcreation.Reapable(freshEntry(2_001), now), "a fresh entry is never reclaimed")
	assert.False(t, isrcreation.Reapable(freshEntry(0), now), "a fresh row without a boundary is not reclaimed")

	assert.True(t, isrcreation.Reapable(leasedEntry("w", 2_000), now))
	assert.False(t, isrcreation.Reapable(leasedEntry("w", 2_001), now), "a live lease is never reclaimed")
	assert.False(t, isrcreation.Reapable(nil, now))
	assert.False(t, isrcreation.Reapable(&isrcreation.EntryRow{CreationState: "UNKNOWN"}, now))
}

func TestEntryViewProjectsTheConsumerContract(t *testing.T) {
	view := freshEntry(2_100).View()
	assert.Equal(t, isrcreation.StateFresh, view.CreationState)
	assert.Nil(t, nil)
	assert.True(t, view.Fresh(2_000))
	assert.False(t, view.Fresh(2_100), "freshness ends at the boundary")

	leaseView := leasedEntry("worker-a", 2_100).View()
	assert.Equal(t, "worker-a", leaseView.OwnerID)
	assert.Equal(t, "token-worker-a", leaseView.LeaseToken)
	assert.False(t, leaseView.Fresh(2_000), "a leased entry is not fresh content")

	assert.Equal(t, isrcreation.EntryView{}, (*isrcreation.EntryRow)(nil).View())
}

func TestSchemaSupportedAcceptsTheCurrentAndLegacyShape(t *testing.T) {
	assert.True(t, isrcreation.SchemaSupported(""))
	assert.True(t, isrcreation.SchemaSupported(isrcreation.SchemaVersion))
	assert.False(t, isrcreation.SchemaSupported("3"))
}

func TestRefusalCodesAreAStableContract(t *testing.T) {
	assert.Equal(t, []string{
		"isr_creation_capacity_exceeded",
		"isr_creation_already_fresh",
		"isr_creation_lease_held",
		"isr_creation_lease_expired",
		"isr_creation_not_owner",
		"isr_creation_capacity_config_mismatch",
		"isr_creation_schema_unsupported",
		"isr_creation_contended",
		"isr_creation_invalid_request",
	}, isrcreation.RefusalCodes)
}

func TestErrorSentinelsMatchByCode(t *testing.T) {
	err := isrcreation.ErrCapacityExceeded
	assert.True(t, errors.Is(err, isrcreation.ErrCapacityExceeded))
	assert.False(t, errors.Is(err, isrcreation.ErrLeaseHeld))
	assert.Equal(t, isrcreation.CodeCapacityExceeded, isrcreation.ErrorCode(err))

	wrapped := fmt.Errorf("wrapped: %w", isrcreation.ErrNotOwner)
	assert.True(t, errors.Is(wrapped, isrcreation.ErrNotOwner))
	assert.Equal(t, isrcreation.CodeNotOwner, isrcreation.ErrorCode(wrapped))

	assert.Equal(t, "", isrcreation.ErrorCode(errors.New("plain")))
	assert.Equal(t, "<nil>", (*isrcreation.Error)(nil).Error())
	assert.Nil(t, (*isrcreation.Error)(nil).Unwrap())
	assert.False(t, (*isrcreation.Error)(nil).Is(isrcreation.ErrLeaseHeld))
	assert.Equal(t, isrcreation.CodeInvalidRequest,
		(&isrcreation.Error{Code: isrcreation.CodeInvalidRequest}).Error())
}
