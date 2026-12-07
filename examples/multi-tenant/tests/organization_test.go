package tests

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"os"

	ddbtypes "github.com/aws/aws-sdk-go-v2/service/dynamodb/types"
	"github.com/gorilla/mux"
	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/handlers"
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

	// Create test tables
	models := []any{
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

	for _, model := range models {
		// EnsureTable is the create-if-missing form, so a second test function
		// (or a second run against the same DynamoDB Local) is not an error.
		err := db.EnsureTable(model)
		if err == nil {
			continue
		}
		// A concurrent creator can still win the describe/create race.
		var existsErr *ddbtypes.ResourceInUseException
		if errors.As(err, &existsErr) {
			continue
		}
		t.Fatalf("Failed to create table for %T: %v", model, err)
	}

	return db
}

func TestCreateOrganization(t *testing.T) {
	db := setupTestDB(t)
	handler := handlers.NewOrganizationHandler(db)

	// Generate a unique slug for this test run to ensure conflict test works reliably
	baseSlug := fmt.Sprintf("test-corp-%d", time.Now().UnixNano())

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
				"owner_email":    "test@test.com",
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
				"slug":           fmt.Sprintf("free-corp-%d", time.Now().UnixNano()),
				"owner_email":    "free@test.com",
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
				"owner_email":    "dup@test.com",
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
	org := &models.Organization{
		ID:     "org#test-123",
		Name:   "Test Organization",
		Slug:   "test-org",
		Plan:   "pro",
		Status: "active",
	}
	err := db.Model(org).Create()
	require.NoError(t, err)
	for _, orgID := range []string{"org#test-123", "org#non-existent"} {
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
			orgID:          "test-123",
			expectedStatus: http.StatusOK,
		},
		{
			name:           "Get non-existent organization",
			orgID:          "non-existent",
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
	org := &models.Organization{
		ID:     "org#test-456",
		Name:   "Settings Test Org",
		Slug:   "settings-test",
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
		ID:       "org#test-456#user#admin",
		OrgID:    "org#test-456",
		UserID:   "user#admin",
		Email:    "settings-admin@example.test",
		OrgEmail: "org#test-456#settings-admin@example.test",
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
	req := httptest.NewRequest("PUT", "/organizations/test-456/settings", bytes.NewReader(body))
	req.Header.Set("Content-Type", "application/json")
	req = mux.SetURLVars(req, map[string]string{"org_id": "test-456"})

	// Add user and organization context. The caller's token is bound to the
	// organization it is updating.
	ctx := context.WithValue(req.Context(), "user_id", "user#admin")
	ctx = context.WithValue(ctx, "org_id", "org#test-456")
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

	for i, p := range plans {
		t.Run(p.plan+" plan signup", func(t *testing.T) {
			payload := map[string]any{
				"name":           "Plan Test Corp",
				"slug":           fmt.Sprintf("plan-test-corp-%d-%d", i, time.Now().UnixNano()),
				"owner_email":    "plan@test.com",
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
