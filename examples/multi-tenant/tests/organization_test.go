package tests

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"testing"
	"time"

	"os"

	"github.com/gorilla/mux"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/handlers"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/internal/testdb"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
)

func setupTestDB(t *testing.T) core.ExtendedDB {
	endpoint := strings.TrimSpace(os.Getenv("DYNAMODB_ENDPOINT"))
	if endpoint == "" {
		endpoint = strings.TrimSpace(os.Getenv("AWS_ENDPOINT_URL"))
	}
	if endpoint == "" {
		endpoint = "http://localhost:8000"
	}

	dbConfig := session.Config{
		Region:   "us-east-1",
		Endpoint: endpoint,
	}
	db, err := tabletheory.New(dbConfig)
	require.NoError(t, err)

	// The tables this package needs are created through the owned helper: the
	// tables this run creates are deleted when the package finishes, and a table
	// that already exists is adopted and never deleted.
	testdb.Provision(t, db, multiTenantExampleTables()...)

	return db
}

// multiTenantExampleTables is the model set the example's suites provision. It is
// in one place so the provisioned schema cannot drift between the packages that
// share these tables.
func multiTenantExampleTables() []any {
	return []any{
		&models.Organization{},
		&models.User{},
		&models.Project{},
		&models.Resource{},
		&models.APIKey{},
		&models.AuditLog{},
		&models.Invitation{},
		&models.UsageReport{},
		&models.Session{},
		&models.Credential{},
		&models.RateLimitWindow{},
	}
}

// fixtureNonce scopes a fixture's identifiers to one run.
//
// These tests share one DynamoDB Local with every other run of this package,
// another package, and a developer's own copy. Fixed identifiers (org#test-123,
// slug test-org, settings-test) therefore let a second run overwrite the first
// run's rows and let a rerun after a failed run observe the previous run's state
// — the collision recorded as adversary ADV-M3TT-R4-01.
func fixtureNonce() string {
	return strconv.FormatInt(time.Now().UnixNano(), 36)
}

func TestCreateOrganization(t *testing.T) {
	db := setupTestDB(t)
	handler := handlers.NewOrganizationHandler(db)

	// Generate a unique slug for this test run to ensure conflict test works
	// reliably, and scope the owner addresses to the run for the same reason.
	nonce := fixtureNonce()
	baseSlug := fmt.Sprintf("test-corp-%s", nonce)

	tests := []struct {
		name           string
		payload        map[string]any
		expectedStatus int
		checkResponse  func(*testing.T, map[string]any)
	}{
		{
			name: "Create organization successfully",
			payload: map[string]any{
				"name":           "Test Corp",
				"slug":           baseSlug,
				"owner_email":    "test-" + nonce + "@test.com",
				"owner_password": "owner-password-1",
			},
			expectedStatus: http.StatusOK,
			checkResponse: func(t *testing.T, resp map[string]any) {
				assert.Equal(t, "Test Corp", resp["name"])
				assert.Equal(t, baseSlug, resp["slug"])
				// Signup creates a free organization: a paid plan is assigned by
				// the server after billing, never selected by the caller.
				assert.Equal(t, "free", resp["plan"])
				assert.Equal(t, "active", resp["status"])
				assert.NotEmpty(t, resp["id"])
				assert.NotEmpty(t, resp["owner_id"])
			},
		},
		{
			name: "Create organization with free plan",
			payload: map[string]any{
				"name":           "Free Corp",
				"slug":           fmt.Sprintf("free-corp-%s", nonce),
				"owner_email":    "free-" + nonce + "@test.com",
				"owner_password": "owner-password-2",
			},
			expectedStatus: http.StatusOK,
			checkResponse: func(t *testing.T, resp map[string]any) {
				assert.Equal(t, "free", resp["plan"])
				limits := resp["limits"].(map[string]any)
				assert.Equal(t, float64(3), limits["max_users"])
				assert.Equal(t, float64(1), limits["max_projects"])
			},
		},
		{
			name: "Missing required fields",
			payload: map[string]any{
				"name": "Incomplete Corp",
			},
			expectedStatus: http.StatusBadRequest,
		},
		{
			name: "Duplicate slug",
			payload: map[string]any{
				"name":           "Duplicate Corp",
				"slug":           baseSlug, // Same as first test
				"owner_email":    "dup-" + nonce + "@test.com",
				"owner_password": "owner-password-3",
			},
			expectedStatus: http.StatusConflict,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			body, _ := json.Marshal(tt.payload)
			req := httptest.NewRequest("POST", "/organizations", bytes.NewReader(body))
			req.Header.Set("Content-Type", "application/json")

			rr := httptest.NewRecorder()
			handler.CreateOrganization(rr, req)

			assert.Equal(t, tt.expectedStatus, rr.Code)

			if tt.checkResponse != nil && rr.Code == http.StatusOK {
				var resp map[string]any
				err := json.Unmarshal(rr.Body.Bytes(), &resp)
				require.NoError(t, err)
				tt.checkResponse(t, resp)
			}
		})
	}
}

func TestGetOrganization(t *testing.T) {
	db := setupTestDB(t)
	handler := handlers.NewOrganizationHandler(db)

	// Create a test organization and the active administrator its routes
	// require. The non-existent-organization case still needs a stored principal
	// bound to that organization so the handler reaches the organization lookup.
	nonce := fixtureNonce()
	presentOrgID := "org#" + nonce
	missingOrgID := "org#missing-" + nonce
	org := &models.Organization{
		ID:     presentOrgID,
		Name:   "Test Organization",
		Slug:   "test-org-" + nonce,
		Plan:   "pro",
		Status: "active",
	}
	err := db.Model(org).Create()
	require.NoError(t, err)
	for _, orgID := range []string{presentOrgID, missingOrgID} {
		require.NoError(t, db.Model(&models.User{
			ID:       orgID + "#user#admin",
			OrgID:    orgID,
			UserID:   "user#admin",
			Email:    "admin-" + orgID + "@example.test",
			OrgEmail: orgID + "#admin@example.test",
			Role:     models.RoleAdmin,
			Status:   models.UserStatusActive,
		}).Create())
	}

	tests := []struct {
		name           string
		orgID          string
		expectedStatus int
	}{
		{
			name:           "Get existing organization",
			orgID:          strings.TrimPrefix(presentOrgID, "org#"),
			expectedStatus: http.StatusOK,
		},
		{
			name:           "Get non-existent organization",
			orgID:          strings.TrimPrefix(missingOrgID, "org#"),
			expectedStatus: http.StatusNotFound,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			req := httptest.NewRequest("GET", "/organizations/"+tt.orgID, nil)
			req = mux.SetURLVars(req, map[string]string{"org_id": tt.orgID})
			// The caller's token is bound to the organization it is fetching;
			// the handler refuses requests for any other organization.
			ctx := context.WithValue(req.Context(), "org_id", "org#"+tt.orgID)
			ctx = context.WithValue(ctx, "user_id", "user#admin")
			req = req.WithContext(ctx)

			rr := httptest.NewRecorder()
			handler.GetOrganization(rr, req)

			assert.Equal(t, tt.expectedStatus, rr.Code)

			if rr.Code == http.StatusOK {
				var resp models.Organization
				err := json.Unmarshal(rr.Body.Bytes(), &resp)
				require.NoError(t, err)
				assert.Equal(t, org.Name, resp.Name)
				assert.Equal(t, org.Plan, resp.Plan)
			}
		})
	}
}

func TestUpdateOrganizationSettings(t *testing.T) {
	db := setupTestDB(t)
	handler := handlers.NewOrganizationHandler(db)

	// Create a test organization
	nonce := fixtureNonce()
	orgID := "org#" + nonce
	org := &models.Organization{
		ID:     orgID,
		Name:   "Settings Test Org",
		Slug:   "settings-test-" + nonce,
		Plan:   "starter",
		Status: "active",
		Settings: models.OrgSettings{
			RequireMFA:     false,
			SessionTimeout: 60,
		},
	}
	err := db.Model(org).Create()
	require.NoError(t, err)
	require.NoError(t, db.Model(&models.User{
		ID:       orgID + "#user#admin",
		OrgID:    orgID,
		UserID:   "user#admin",
		Email:    "settings-admin-" + nonce + "@example.test",
		OrgEmail: orgID + "#settings-admin@example.test",
		Role:     models.RoleAdmin,
		Status:   models.UserStatusActive,
	}).Create())

	// Test updating settings
	newSettings := models.OrgSettings{
		RequireMFA:     true,
		SessionTimeout: 120,
		AllowedDomains: []string{"test.com", "example.com"},
	}

	body, _ := json.Marshal(newSettings)
	orgPathID := strings.TrimPrefix(orgID, "org#")
	req := httptest.NewRequest("PUT", "/organizations/"+orgPathID+"/settings", bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req = mux.SetURLVars(req, map[string]string{"org_id": orgPathID})

	// Add user and organization context. The caller's token is bound to the
	// organization it is updating.
	ctx := context.WithValue(req.Context(), "user_id", "user#admin")
	ctx = context.WithValue(ctx, "org_id", orgID)
	req = req.WithContext(ctx)

	rr := httptest.NewRecorder()
	handler.UpdateOrganizationSettings(rr, req)

	assert.Equal(t, http.StatusOK, rr.Code)

	// Verify the settings were updated
	var updatedOrg models.Organization
	err = json.Unmarshal(rr.Body.Bytes(), &updatedOrg)
	require.NoError(t, err)
	assert.True(t, updatedOrg.Settings.RequireMFA)
	assert.Equal(t, 120, updatedOrg.Settings.SessionTimeout)
	assert.Equal(t, []string{"test.com", "example.com"}, updatedOrg.Settings.AllowedDomains)
}

func TestOrganizationPlanLimits(t *testing.T) {
	db := setupTestDB(t)
	handler := handlers.NewOrganizationHandler(db)

	// A public signup creates a free organization: plan assignment is a server
	// decision, so any caller-supplied plan beyond free is refused outright.
	plans := []struct {
		plan          string
		expectedUsers int
		expectedProj  int
		expectedAPIs  int
		escalation    bool
	}{
		{"", 3, 1, 10000, false},
		{"free", 3, 1, 10000, false},
		{"starter", 0, 0, 0, true},
		{"pro", 0, 0, 0, true},
		{"enterprise", 0, 0, 0, true},
	}

	planNonce := fixtureNonce()
	for i, p := range plans {
		t.Run(p.plan+" plan signup", func(t *testing.T) {
			payload := map[string]any{
				"name":           "Plan Test Corp",
				"slug":           fmt.Sprintf("plan-test-corp-%d-%s", i, planNonce),
				"owner_email":    fmt.Sprintf("plan-%d-%s@test.com", i, planNonce),
				"owner_password": "owner-password-4",
			}
			if p.plan != "" {
				payload["plan"] = p.plan
			}

			body, _ := json.Marshal(payload)
			req := httptest.NewRequest("POST", "/organizations", bytes.NewReader(body))
			req.Header.Set("Content-Type", "application/json")

			rr := httptest.NewRecorder()
			handler.CreateOrganization(rr, req)

			if p.escalation {
				require.Equal(t, http.StatusForbidden, rr.Code,
					"a public signup must not select the %s plan", p.plan)
				return
			}

			require.Equal(t, http.StatusOK, rr.Code)

			var resp map[string]any
			require.NoError(t, json.Unmarshal(rr.Body.Bytes(), &resp))
			require.Equal(t, models.PlanFree, resp["plan"])

			limits := resp["limits"].(map[string]any)
			assert.Equal(t, float64(p.expectedUsers), limits["max_users"])
			assert.Equal(t, float64(p.expectedProj), limits["max_projects"])
			assert.Equal(t, float64(p.expectedAPIs), limits["max_api_requests"])
		})
	}
}

// ADV-M3TT-R4-02: Organization.Slug is declared `sparse` but, before this test,
// carried no `omitempty`, so an organization created without a slug wrote
// `slug: ""` as the gsi-slug partition key and DynamoDB rejected the entire item
// with a ValidationException. The example never creates one without a slug, which
// is why the note was latent rather than live — but the model is a public shape,
// and a sparse key that is written empty is not sparse.
func TestReproOrganizationSlugSparseFieldIsOmitted(t *testing.T) {
	db := setupTestDB(t)

	org := &models.Organization{
		ID:     fmt.Sprintf("org#sparse-%d", time.Now().UnixNano()),
		Name:   "Sparse Key Org",
		Plan:   models.PlanFree,
		Status: "active",
	}

	require.NoError(t, db.Model(org).Create(),
		"an organization without a slug must be storable: a sparse index key is omitted, not written empty")

	var stored models.Organization
	require.NoError(t, db.Model(&models.Organization{ID: org.ID}).First(&stored))
	assert.Empty(t, stored.Slug, "the stored row carries no slug")
	assert.Equal(t, org.Name, stored.Name)
}

// ADV-M3TT-R4-01: the fixtures in this package used to identify their rows with
// constants (org#test-123, slug test-org, settings-test, org#test-456). Two runs
// against the same DynamoDB Local — two package runs, two packages, or a rerun
// after a failed run — then wrote the same primary keys: the later run overwrote
// the earlier one's organization, and a rerun observed the state a previous run
// left behind instead of building its own.
//
// The two fixture scopes below are what the tests in this file use, so the
// assertion is that they produce distinct rows that both survive.
func TestReproFixtureIdentifiersAreRunScoped(t *testing.T) {
	db := setupTestDB(t)

	type scope struct {
		orgID string
		slug  string
		name  string
	}
	build := func(label string) scope {
		nonce := fixtureNonce()
		return scope{
			orgID: "org#scope-" + nonce + "-" + label,
			slug:  "scope-" + nonce + "-" + label,
			name:  "Scoped " + label,
		}
	}

	first := build("first")
	second := build("second")
	require.NotEqual(t, first.orgID, second.orgID,
		"two fixture scopes must not address one row")
	require.NotEqual(t, first.slug, second.slug,
		"two fixture scopes must not claim one slug")

	for _, fixture := range []scope{first, second} {
		require.NoError(t, db.Model(&models.Organization{
			ID:     fixture.orgID,
			Slug:   fixture.slug,
			Name:   fixture.name,
			Plan:   models.PlanFree,
			Status: "active",
		}).Create())
	}

	// Both rows are readable with their own content: the second write did not
	// replace the first.
	for _, fixture := range []scope{first, second} {
		var stored models.Organization
		require.NoError(t, db.Model(&models.Organization{ID: fixture.orgID}).First(&stored))
		assert.Equal(t, fixture.name, stored.Name)
		assert.Equal(t, fixture.slug, stored.Slug)
	}
}
