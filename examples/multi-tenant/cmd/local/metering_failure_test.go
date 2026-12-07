package main

// The metered write path has to tell the truth when the store refuses a usage
// row. This fixture injects exactly one failure — writing a usage row — into an
// otherwise real DynamoDB Local store, so the served chain is the chain main
// serves and the only simulated part is the fault being observed.

import (
	"errors"
	"fmt"
	"net/http"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/handlers"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
)

// failingResourceStore is the real store with one failure injected: creating a
// usage row. Reads, sessions, and limiter buckets still run against DynamoDB
// Local.
type failingResourceStore struct {
	core.ExtendedDB

	err error
}

// Model fails the create of a usage row and delegates every other model.
func (f *failingResourceStore) Model(model any) core.Query {
	query := f.ExtendedDB.Model(model)
	if _, ok := model.(*models.Resource); !ok {
		return query
	}
	return &failingCreateQuery{Query: query, err: f.err}
}

// failingCreateQuery reports the store's error when a usage row is created.
type failingCreateQuery struct {
	core.Query

	err error
}

// Create reports the injected store failure.
func (q *failingCreateQuery) Create() error { return q.err }

// TestReproADV_M3TT_R3_MeterFailureIsReportedThroughTheLocalEntrypoint requires
// the metered write path to tell the truth when the store refuses a usage row.
//
// The served request still succeeds: metering is billing telemetry about a
// request the framework already answered, so a store fault must not become the
// caller's error. What must not happen is silence — before the fix the failure
// was discarded, so an operator learned nothing and the tenant was never billed
// while the response said the request had been served.
func TestReproADV_M3TT_R3_MeterFailureIsReportedThroughTheLocalEntrypoint(t *testing.T) {
	store := meteringStore(t)
	tenant := newMeteringTenant(t, store)

	storeFailure := errors.New("usage table is unavailable")
	var reported []handlers.MeterFailure
	handler := newLocalHandlerWithMeterReporting(
		&failingResourceStore{ExtendedDB: store, err: storeFailure},
		func(failure handlers.MeterFailure) { reported = append(reported, failure) },
	)
	token := tenant.signIn(t, handler)

	recorder := meteringCall(t, handler, http.MethodGet, tenant.orgPath(), token, "", "")
	require.Equal(t, http.StatusOK, recorder.Code,
		"a failed usage write must not fail the request the caller made: %s", recorder.Body.String())

	require.Len(t, reported, 1, "a failed usage write must be reported exactly once")
	require.ErrorIs(t, reported[0].Err, storeFailure,
		"the report must carry the store's own error, not a summary that hides it")
	require.Equal(t, tenant.orgID, reported[0].OrgID,
		"the report must name the tenant whose usage was not recorded")
	require.Equal(t, http.MethodGet, reported[0].Method)
	require.Empty(t, tenant.usageRows(t),
		"the fixture must not find a row that was never persisted")

	// The reporter renders a line an operator can act on, and it carries no
	// credential from the request.
	line := reported[0].Error()
	require.Contains(t, line, storeFailure.Error())
	require.Contains(t, line, "usage table is unavailable")
}

// TestMeterSuccessIsNotReportedAsAFailure keeps the reporter honest in the other
// direction: a usage row that was written is not a failure, so a healthy store
// reports nothing.
func TestMeterSuccessIsNotReportedAsAFailure(t *testing.T) {
	store := meteringStore(t)
	tenant := newMeteringTenant(t, store)

	var reported []handlers.MeterFailure
	handler := newLocalHandlerWithMeterReporting(
		store,
		func(failure handlers.MeterFailure) { reported = append(reported, failure) },
	)
	token := tenant.signIn(t, handler)

	recorder := meteringCall(t, handler, http.MethodGet, tenant.orgPath(), token, "", "")
	require.Equal(t, http.StatusOK, recorder.Code, recorder.Body.String())
	require.Len(t, tenant.usageRows(t), 1,
		"a served request must be billed exactly once")
	require.Empty(t, reported,
		"a persisted usage row is not a failure and must not be reported as one, got %s",
		fmt.Sprint(reported))
}
