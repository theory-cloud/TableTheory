package main

// A usage write the store refuses must be reported, not discarded. This fixture
// injects exactly one failure — creating a usage row — into an otherwise real
// DynamoDB Local store and drives the composition an invocation really runs.

import (
	"context"
	"errors"
	"net/http"
	"net/url"
	"testing"

	"github.com/aws/aws-lambda-go/events"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/handlers"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
)

// failingResourceStore is the real store with one failure injected: creating a
// usage row.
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

// TestReproADV_M3TT_R3_MeterFailureIsReportedThroughAPIGateway requires the
// invocation path to report a usage write the store refused. The invocation is
// still answered — billing telemetry must not become the caller's error — and
// nothing claims the row was written.
func TestReproADV_M3TT_R3_MeterFailureIsReportedThroughAPIGateway(t *testing.T) {
	f := newRouteMatrix(t)
	_ = meteringSecret(t)

	storeFailure := errors.New("usage table is unavailable")
	var reported []handlers.MeterFailure
	reporting := &failingResourceStore{ExtendedDB: f.db, err: storeFailure}

	keyContext := authorizeKey(t, f.wireKey(f.scopedKeyID, f.scopedKeySecret))
	event := events.APIGatewayProxyRequest{
		HTTPMethod:            http.MethodGet,
		Path:                  f.orgPath("projects", url.PathEscape(f.assignedProject)),
		Headers:               map[string]string{"Content-Type": "application/json"},
		QueryStringParameters: map[string]string{},
		RequestContext:        events.APIGatewayProxyRequestContext{Authorizer: keyContext},
	}
	response, err := serveAPIWithStore(context.Background(), event, reporting,
		func(failure handlers.MeterFailure) { reported = append(reported, failure) })
	require.NoError(t, err)
	require.Equal(t, http.StatusOK, response.StatusCode,
		"a failed usage write must not fail the invocation: %s", response.Body)

	require.Len(t, reported, 1, "a failed usage write must be reported exactly once")
	require.ErrorIs(t, reported[0].Err, storeFailure,
		"the report must carry the store's own error")
	require.Equal(t, f.orgID, reported[0].OrgID,
		"the report must name the tenant whose usage was not recorded")

	var rows []models.Resource
	require.NoError(t, f.db.Model(&models.Resource{}).Where("OrgID", "=", f.orgID).All(&rows))
	require.Empty(t, rows, "the fixture must not find a row that was never persisted")
}

// TestAuthorizerContextIsWhatMetersAPIGateway pins the wiring the sparse and
// budget tests rely on: the authorizer's context is the identity metering bills,
// so an invocation the authorizer attached no tenant to is not billable.
func TestAuthorizerContextIsWhatMetersAPIGateway(t *testing.T) {
	f := newRouteMatrix(t)
	secret := meteringSecret(t)

	status, body := f.proxyDispatch(t, "project", http.MethodGet,
		f.orgPath(), map[string]interface{}{}, "")
	require.Equal(t, http.StatusForbidden, status, body)
	require.Empty(t, f.meteredOrgRows(t),
		"an invocation with no tenant identity must not be billable")

	// The same route with an authorizer context is billed, which is what makes
	// the assertion above about identity rather than about the route.
	bearerContext := authorizeBearer(t, f.issueSessionRow(t, secret, f.adminID))
	status, body = f.proxyDispatch(t, "project", http.MethodGet, f.orgPath(), bearerContext, "")
	require.Equal(t, http.StatusOK, status, body)
	rows := f.meteredOrgRows(t)
	require.Len(t, rows, 1)
	require.Empty(t, rows[0].ProjectID)
	require.Empty(t, rows[0].APIKeyID)
}
