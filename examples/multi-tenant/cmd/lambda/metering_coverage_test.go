package main

// Real-DynamoDB coverage for the API Gateway entrypoint's billed-usage path.
//
// An invocation's identity does not come from a router middleware: it comes from
// an authorizer whose context API Gateway attaches to the event. These tests
// therefore obtain the identity the way an invocation does — by running the real
// authorizer — and then serve the route through dispatch with the context that
// authorizer returned. That is the served wiring, not a reconstruction of it.

import (
	"net/http"
	"net/url"
	"strconv"
	"testing"
	"time"

	"github.com/aws/aws-lambda-go/events"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/auth"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
)

// meteringSecret is the signing secret this fixture configures. It is generated
// per test run and never checked in: the example ships no secret, and a constant
// here would be the value an attacker reads to forge a token.
func meteringSecret(t *testing.T) string {
	t.Helper()
	secret := "m3r4-apigateway-proof-" + strconv.FormatInt(time.Now().UnixNano(), 36)
	t.Setenv(auth.EnvSecret, secret)
	return secret
}

// issueSessionRow creates the session row a token must name, and returns the
// signed token that names it. The row is the authority; the signature only
// carries the claim.
func (f *routeMatrix) issueSessionRow(t *testing.T, secret, userID string) string {
	t.Helper()

	jti, err := auth.NewSessionID()
	require.NoError(t, err)
	now := time.Now()
	expiresAt := now.Add(auth.SessionTTL)

	require.NoError(t, f.db.Model(&models.Session{
		ID:        "session#" + jti,
		OrgID:     f.orgID,
		UserID:    userID,
		JTI:       jti,
		Issuer:    auth.Issuer,
		Audience:  auth.Audience,
		IssuedAt:  now.UTC(),
		ExpiresAt: expiresAt.Unix(),
	}).Create())

	token, err := auth.Sign(secret, auth.Claims{
		Subject:   userID,
		OrgID:     f.orgID,
		Issuer:    auth.Issuer,
		Audience:  auth.Audience,
		JTI:       jti,
		IssuedAt:  now.Unix(),
		ExpiresAt: expiresAt.Unix(),
	})
	require.NoError(t, err)
	return token
}

// authorizeBearer runs the real JWT authorizer for a token and returns the
// context API Gateway would attach to the invocation.
func authorizeBearer(t *testing.T, token string) map[string]interface{} {
	t.Helper()

	response, err := authorizeJWT(events.APIGatewayCustomAuthorizerRequestTypeRequest{
		Type:      "REQUEST",
		MethodArn: "arn:aws:execute-api:us-east-1:123456789012:api/dev/GET/organizations",
		Headers:   map[string]string{"Authorization": "Bearer " + token},
	})
	require.NoError(t, err, "the authorizer must accept a token naming a live session")
	return response.Context
}

// authorizeKey runs the real API-key authorizer for a wire key.
func authorizeKey(t *testing.T, wireKey string) map[string]interface{} {
	t.Helper()

	response, err := authorizeAPIKey(events.APIGatewayCustomAuthorizerRequestTypeRequest{
		Type:      "REQUEST",
		MethodArn: "arn:aws:execute-api:us-east-1:123456789012:api/dev/GET/organizations",
		Headers:   map[string]string{"X-API-Key": wireKey},
	})
	require.NoError(t, err, "the authorizer must accept a live key")
	return response.Context
}

// rowsWithProject returns the usage rows attributed to one project.
func rowsWithProject(rows []models.Resource, projectID string) []models.Resource {
	matched := make([]models.Resource, 0, len(rows))
	for _, row := range rows {
		if row.ProjectID == projectID {
			matched = append(matched, row)
		}
	}
	return matched
}

// rowsWithKey returns the usage rows attributed to one API key.
func rowsWithKey(rows []models.Resource, keyID string) []models.Resource {
	matched := make([]models.Resource, 0, len(rows))
	for _, row := range rows {
		if row.APIKeyID == keyID {
			matched = append(matched, row)
		}
	}
	return matched
}

// projectIndexRows asks the sparse project index which rows it holds.
func (f *routeMatrix) projectIndexRows(t *testing.T, projectID string) []models.Resource {
	t.Helper()

	var rows []models.Resource
	require.NoError(t, f.db.Model(&models.Resource{}).
		Index("gsi-project-resources").
		Where("ProjectID", "=", projectID).
		All(&rows), "querying the project usage index must succeed")
	return rows
}

// keyIndexRows asks the sparse API-key index which rows it holds.
func (f *routeMatrix) keyIndexRows(t *testing.T, keyID string) []models.Resource {
	t.Helper()

	var rows []models.Resource
	require.NoError(t, f.db.Model(&models.Resource{}).
		Index("gsi-apikey-usage").
		Where("APIKeyID", "=", keyID).
		All(&rows), "querying the API-key usage index must succeed")
	return rows
}

// TestReproADV_M3TT_R3_01SparseUsageKeysAreOmittedThroughAPIGateway is the
// failing-first reproduction for ADV-M3TT-R3-01 at this entrypoint.
//
// Four invocation shapes must each persist exactly one usage row: a session on a
// projectless route, a session on a project-bearing route, an API key on a
// projectless route, and an API key on a project-bearing route. An attribution
// the request did not carry is absent from the row, never an empty string.
//
// Before the fix a projectless invocation produced an empty-string
// secondary-index key, DynamoDB rejected the item, and the discarded error made
// the invocation look billed when nothing had been written.
func TestReproADV_M3TT_R3_01SparseUsageKeysAreOmittedThroughAPIGateway(t *testing.T) {
	f := newRouteMatrix(t)
	secret := meteringSecret(t)

	require.Empty(t, f.meteredOrgRows(t), "the fixture must start with no billed usage")

	sessionContext := authorizeBearer(t, f.issueSessionRow(t, secret, f.adminID))

	// 1. Session-authenticated, projectless.
	status, body := f.proxyDispatch(t, "project", http.MethodGet, f.orgPath(), sessionContext, "")
	require.Equal(t, http.StatusOK, status, body)
	rows := f.meteredOrgRows(t)
	require.Len(t, rows, 1, "a served session invocation must persist exactly one usage row")
	require.Empty(t, rows[0].ProjectID, "a projectless invocation must not attribute a project")
	require.Empty(t, rows[0].APIKeyID, "a session invocation must not attribute an API key")
	require.Equal(t, f.adminID, rows[0].UserID, "the row must name the authorizer's user")
	require.Empty(t, f.projectIndexRows(t, f.assignedProject),
		"a projectless row must not appear in the project usage index")
	require.Empty(t, f.keyIndexRows(t, f.orgKeyID),
		"a session row must not appear in the API-key usage index")

	// 2. Session-authenticated, project-bearing.
	status, body = f.proxyDispatch(t, "project", http.MethodGet,
		f.orgPath("projects", url.PathEscape(f.assignedProject)), sessionContext, "")
	require.Equal(t, http.StatusOK, status, body)
	rows = f.meteredOrgRows(t)
	require.Len(t, rows, 2, "a served project invocation must persist exactly one more usage row")
	require.Len(t, rowsWithProject(rows, f.assignedProject), 1,
		"exactly one row must carry the project the invocation named")
	require.Len(t, f.projectIndexRows(t, f.assignedProject), 1,
		"a project-bearing row must be indexed under its project")

	// 3. API key, projectless.
	orgKeyContext := authorizeKey(t, f.wireKey(f.orgKeyID, f.orgKeySecret))
	status, body = f.proxyDispatch(t, "project", http.MethodGet, f.orgPath(), orgKeyContext, "")
	require.Equal(t, http.StatusForbidden, status,
		"an API-key caller has no user row, so the organization read itself is refused: %s", body)
	rows = f.meteredOrgRows(t)
	require.Len(t, rows, 3, "a served key invocation must persist exactly one usage row")
	keyRows := rowsWithKey(rows, f.orgKeyID)
	require.Len(t, keyRows, 1, "exactly one row must name the organization-wide key")
	require.Empty(t, keyRows[0].ProjectID, "an organization-wide key must not attribute a project")
	require.Len(t, rowsWithProject(rows, f.assignedProject), 1,
		"a projectless key row must not join the project's usage")

	// 4. API key, project-bearing.
	scopedKeyContext := authorizeKey(t, f.wireKey(f.scopedKeyID, f.scopedKeySecret))
	status, body = f.proxyDispatch(t, "project", http.MethodGet,
		f.orgPath("projects", url.PathEscape(f.assignedProject)), scopedKeyContext, "")
	require.Equal(t, http.StatusOK, status, body)
	rows = f.meteredOrgRows(t)
	require.Len(t, rows, 4, "a served scoped-key invocation must persist exactly one usage row")
	scopedRows := rowsWithKey(rows, f.scopedKeyID)
	require.Len(t, scopedRows, 1, "exactly one row must name the scoped key")
	require.Equal(t, f.assignedProject, scopedRows[0].ProjectID,
		"a project-bearing key row must carry its project attribution")
	require.Len(t, rowsWithProject(rows, f.assignedProject), 2,
		"both project-bearing rows must carry the project")
	require.Len(t, f.projectIndexRows(t, f.assignedProject), 2,
		"both project-bearing rows must be indexed under their project")
	require.Len(t, f.keyIndexRows(t, f.scopedKeyID), 1,
		"a scoped-key row must be indexed under its key")
}
