package main

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// meteringDB builds the store the local entrypoint's whole chain needs,
// including the usage rows metering writes and the buckets the limiter counts
// in.
func meteringDB(t *testing.T) core.ExtendedDB {
	t.Helper()

	db, err := tabletheory.NewWithClient(session.Config{Region: "us-east-1"}, fakedb.New())
	require.NoError(t, err)
	for _, model := range []any{
		&models.Organization{},
		&models.User{},
		&models.Project{},
		&models.Resource{},
		&models.APIKey{},
		&models.Invitation{},
		&models.AuditLog{},
		&models.UsageReport{},
		&models.Session{},
		&models.Credential{},
		&models.RateLimitWindow{},
	} {
		require.NoError(t, db.CreateTable(model))
	}
	return db
}

// meteredRows returns every usage row metering has written for one tenant.
func meteredRows(t *testing.T, db core.ExtendedDB, orgID string) []models.Resource {
	t.Helper()

	var rows []models.Resource
	require.NoError(t, db.Model(&models.Resource{}).Where("OrgID", "=", orgID).All(&rows),
		"reading the tenant's usage rows must succeed")
	return rows
}

// localCall serves one request through the handler main serves, with the
// credential the caller would really present.
func localCall(t *testing.T, handler http.Handler, method, path, token, apiKey, body string) *httptest.ResponseRecorder {
	t.Helper()

	request := httptest.NewRequest(method, path, strings.NewReader(body))
	request.Header.Set("Content-Type", "application/json")
	if token != "" {
		request.Header.Set("Authorization", "Bearer "+token)
	}
	if apiKey != "" {
		request.Header.Set("X-API-Key", apiKey)
	}
	recorder := httptest.NewRecorder()
	handler.ServeHTTP(recorder, request)
	return recorder
}

// TestReproTT6LocalEntrypointMetersAuthenticatedReads is the end-to-end
// reproduction for TT-6: it drives a served authenticated read through the
// exact handler main serves (newLocalHandler) and requires that the read is
// billed exactly once, with the caller's organization, user, and — when the
// caller used one — API key on the row.
//
// It is the failing-first form of the finding. The handler-level repro
// (handlers/security_repro_test.go) injects the tenant identity into the
// request context itself, so it cannot see the entrypoint's middleware order.
// The local server attaches that identity inside authMiddleware, and before the
// fix the shared route table registered metering ahead of every middleware the
// entrypoint adds — so an authenticated read was served while metering ran
// against a request that had no organization yet, and nothing was billed.
//
// The public exchanges and the refused request are the non-applicable
// controls: a request that carries no tenant identity is not billable, so those
// steps must leave the row count alone while still being served (or refused)
// normally.
func TestReproTT6LocalEntrypointMetersAuthenticatedReads(t *testing.T) {
	t.Setenv("JWT_SECRET", "metering-exact-wiring-secret")

	db := meteringDB(t)
	handler := newLocalHandler(db)

	const (
		slug     = "metering"
		email    = "owner@metering.test"
		password = "correct-horse-battery"
	)

	// A public exchange creates the tenant. It carries no organization identity
	// when it is served, so it is not billable to anyone.
	signup := localCall(t, handler, http.MethodPost, "/organizations", "", "",
		`{"name":"Metering","slug":"`+slug+`","owner_email":"`+email+`","owner_password":"`+password+`"}`)
	require.Equal(t, http.StatusOK, signup.Code, signup.Body.String())

	var org models.Organization
	require.NoError(t, json.Unmarshal(signup.Body.Bytes(), &org))
	require.True(t, strings.HasPrefix(org.ID, "org#"), "signup must return the created tenant")
	require.Empty(t, meteredRows(t, db, org.ID),
		"a public exchange must not be metered: there is no tenant identity to bill yet")

	// The credential exchange is public too, and equally unbillable.
	login := localCall(t, handler, http.MethodPost, "/sessions", "", "",
		`{"org_slug":"`+slug+`","email":"`+email+`","password":"`+password+`"}`)
	require.Equal(t, http.StatusOK, login.Code, login.Body.String())

	var issued struct {
		Token string `json:"token"`
	}
	require.NoError(t, json.Unmarshal(login.Body.Bytes(), &issued))
	require.NotEmpty(t, issued.Token)
	require.Empty(t, meteredRows(t, db, org.ID),
		"a public exchange must not be metered")

	orgPath := "/organizations/" + strings.ReplaceAll(org.ID, "#", "%23")

	// The finding: an ordinary authenticated read, served through the entrypoint
	// main serves, is billed usage — exactly one row, attributed to the caller.
	read := localCall(t, handler, http.MethodGet, orgPath, issued.Token, "", "")
	require.Equal(t, http.StatusOK, read.Code, read.Body.String())

	rows := meteredRows(t, db, org.ID)
	require.Len(t, rows, 1,
		"an authenticated read served by the local entrypoint must write exactly one usage row")
	require.Equal(t, org.ID, rows[0].OrgID, "the usage row must be billed to the caller's organization")
	require.Equal(t, org.OwnerID, rows[0].UserID, "the usage row must name the authenticated user")
	require.Empty(t, rows[0].APIKeyID, "a session-authenticated read is not attributed to an API key")
	require.Equal(t, models.ResourceTypeAPI, rows[0].Type)
	require.Equal(t, 1.0, rows[0].Quantity)
	require.Equal(t, "requests", rows[0].Unit)

	// Ordinary-use control: a second authenticated read is still served normally
	// and still billed exactly once. Metering must not gate or perturb the read.
	ordinary := localCall(t, handler, http.MethodGet, orgPath+"/projects", issued.Token, "", "")
	require.Equal(t, http.StatusOK, ordinary.Code, ordinary.Body.String())
	require.Len(t, meteredRows(t, db, org.ID), 2,
		"every served authenticated read is one billable request")

	// API-key control: an API-key read is billed to the key as well as to the
	// organization. Creating the project and the key are themselves served
	// authenticated requests, so the count moves by two before the key read
	// does.
	project := localCall(t, handler, http.MethodPost, orgPath+"/projects", issued.Token, "",
		`{"name":"Metering","slug":"metering"}`)
	require.Equal(t, http.StatusOK, project.Code, project.Body.String())

	var created models.Project
	require.NoError(t, json.Unmarshal(project.Body.Bytes(), &created))
	require.NotEmpty(t, created.ProjectID)
	require.Len(t, meteredRows(t, db, org.ID), 3,
		"creating a project is a served authenticated request")

	keyBody := localCall(t, handler, http.MethodPost, orgPath+"/api-keys", issued.Token, "", `{"name":"metering"}`)
	require.Equal(t, http.StatusOK, keyBody.Code, keyBody.Body.String())

	var key struct {
		KeyID string `json:"key_id"`
		Key   string `json:"key"`
	}
	require.NoError(t, json.Unmarshal(keyBody.Body.Bytes(), &key))
	require.NotEmpty(t, key.Key)
	require.Len(t, meteredRows(t, db, org.ID), 4,
		"creating an API key is a served authenticated request")

	projectPath := orgPath + "/projects/" + strings.ReplaceAll(created.ProjectID, "#", "%23")
	keyRead := localCall(t, handler, http.MethodGet, projectPath, "", key.Key, "")
	require.Equal(t, http.StatusOK, keyRead.Code, keyRead.Body.String())

	rows = meteredRows(t, db, org.ID)
	require.Len(t, rows, 5, "the API-key read must be billed exactly once")

	var keyRows []models.Resource
	for _, row := range rows {
		if row.APIKeyID != "" {
			keyRows = append(keyRows, row)
		}
	}
	require.Len(t, keyRows, 1, "exactly one usage row must carry the API key attribution")
	require.Equal(t, key.KeyID, keyRows[0].APIKeyID)
	require.Equal(t, org.ID, keyRows[0].OrgID)
	require.Empty(t, keyRows[0].UserID, "an API-key request is attributed to the key, not to a user")

	// No-identity control: a request the entrypoint refuses carries no tenant
	// identity, so it is not billable and must leave the rows untouched.
	anonymous := localCall(t, handler, http.MethodGet, projectPath, "", "", "")
	require.Equal(t, http.StatusUnauthorized, anonymous.Code, anonymous.Body.String())
	require.Len(t, meteredRows(t, db, org.ID), 5,
		"a request refused before authentication must not be metered")
}
