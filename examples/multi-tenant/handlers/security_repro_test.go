package handlers

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/stretchr/testify/require"

	"github.com/theory-cloud/tabletheory/v7"
	"github.com/theory-cloud/tabletheory/v7/examples/multi-tenant/models"
	"github.com/theory-cloud/tabletheory/v7/pkg/core"
	"github.com/theory-cloud/tabletheory/v7/pkg/session"
	"github.com/theory-cloud/tabletheory/v7/pkg/testing/fakedb"
)

// This file holds the failing-first reproductions for the 2026-12-06 security
// findings TT-2, TT-3, TT-4, TT-5 and TT-6. Each test states the behavior the
// example must guarantee; every one of them fails on the tree that carries the
// finding and passes once the finding is fixed. They are kept as regression
// rows: a later change that reopens one of these behaviors fails here first.

// securityReproDB builds a store with every model the security repros touch,
// including the TTL-bearing invitation and audit tables they used to avoid.
func securityReproDB(t *testing.T, seed ...any) core.ExtendedDB {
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
		&models.Session{},
		&models.Credential{},
		&models.RateLimitWindow{},
	} {
		require.NoError(t, db.CreateTable(model))
	}
	for _, model := range seed {
		require.NoError(t, db.Model(model).Create())
	}
	return db
}

// securityReproRequest builds a request for the shared router carrying the
// trusted tenant context an entrypoint attaches after authentication.
func securityReproRequest(method, path, userID, apiKeyID, body string) *http.Request {
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	ctx := req.Context()
	ctx = context.WithValue(ctx, "org_id", testOrgID)
	if userID != "" {
		ctx = context.WithValue(ctx, "user_id", userID)
	}
	if apiKeyID != "" {
		ctx = context.WithValue(ctx, "api_key_id", apiKeyID)
	}
	return req.WithContext(ctx)
}

// TestReproTT2OrganizationListingIsMembershipScoped is the cross-tenant
// negative control for TT-2: a principal must see only the organizations where
// it holds a stored membership, never the whole tenant table.
func TestReproTT2OrganizationListingIsMembershipScoped(t *testing.T) {
	const foreignOrgID = "org#foreign"

	caller := principalUser(testOrgID, "user#caller", models.RoleMember, models.UserStatusActive)
	foreignOrg := &models.Organization{
		ID:     foreignOrgID,
		Slug:   "foreign",
		Name:   "Foreign",
		Plan:   models.PlanFree,
		Status: "active",
	}
	foreignOwner := principalUser(foreignOrgID, "user#foreign-owner", models.RoleOwner, models.UserStatusActive)

	db := securityReproDB(t, testOrganization(), caller, foreignOrg, foreignOwner)
	router := NewRouter(db)

	rec := serveRoute(router, securityReproRequest(http.MethodGet, "/organizations", "user#caller", "", ""))
	require.Equal(t, http.StatusOK, rec.Code)

	var listed []models.Organization
	require.NoError(t, json.Unmarshal(rec.Body.Bytes(), &listed))

	ids := make([]string, 0, len(listed))
	for _, org := range listed {
		ids = append(ids, org.ID)
	}
	require.Equal(t, []string{testOrgID}, ids,
		"a member must see only its own organization, never a foreign tenant")
}

// TestReproTT3PublicSignupCannotSelectAPaidPlan is the plan-escalation control
// for TT-3: plan assignment is server-side, so a public signup cannot hand
// itself enterprise limits.
func TestReproTT3PublicSignupCannotSelectAPaidPlan(t *testing.T) {
	db := securityReproDB(t)
	router := NewRouter(db)

	body := `{"name":"Escalate","slug":"escalate","owner_email":"owner@escalate.test",` +
		`"owner_password":"a-long-enough-password","plan":"enterprise"}`
	req := httptest.NewRequest(http.MethodPost, "/organizations", strings.NewReader(body))
	rec := serveRoute(router, req)

	require.Equal(t, http.StatusForbidden, rec.Code,
		"a caller-supplied plan must be refused; plan assignment is a server decision")

	var orgs []models.Organization
	require.NoError(t, db.Model(&models.Organization{}).All(&orgs))
	require.Empty(t, orgs, "a refused signup must not persist an organization")
}

// TestReproTT4InvitationAcceptIsAtomic is the ten-goroutine single-token race
// for TT-4: one invitation, ten parallel accepts, exactly one success.
func TestReproTT4InvitationAcceptIsAtomic(t *testing.T) {
	t.Setenv("JWT_SECRET", "repro-signing-secret")

	org := &models.Organization{
		ID:        testOrgID,
		Slug:      "acme",
		Name:      "Acme",
		Plan:      models.PlanFree,
		Status:    "active",
		Limits:    models.PlanLimits{MaxUsers: 3},
		UserCount: 1,
	}
	owner := principalUser(testOrgID, "user#owner", models.RoleOwner, models.UserStatusActive)
	invitation := &models.Invitation{
		ID:        fmt.Sprintf("%s#invite#%s", testOrgID, "invite-1"),
		OrgID:     testOrgID,
		InviteID:  "invite-1",
		Email:     "invitee@example.test",
		Role:      models.RoleMember,
		InvitedBy: "user#owner",
		Token:     "single-use-token",
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
	}

	db := securityReproDB(t, org, owner, invitation)
	router := NewRouter(db)

	const attempts = 10
	var (
		wait      sync.WaitGroup
		mu        sync.Mutex
		accepted  int
		refused   int
		responses []int
	)
	for i := 0; i < attempts; i++ {
		wait.Add(1)
		go func() {
			defer wait.Done()
			rec := serveRoute(router, httptest.NewRequest(
				http.MethodPost,
				"/invitations/accept",
				strings.NewReader(`{"token":"single-use-token","password":"invitee-password","first_name":"I","last_name":"N"}`),
			))
			mu.Lock()
			responses = append(responses, rec.Code)
			switch rec.Code {
			case http.StatusOK:
				accepted++
			default:
				refused++
			}
			mu.Unlock()
		}()
	}
	wait.Wait()

	require.Equal(t, 1, accepted,
		"exactly one of %d parallel accepts may consume the invitation (responses: %v)", attempts, responses)
	require.Equal(t, attempts-1, refused,
		"every other parallel accept must be refused (responses: %v)", responses)

	var users []models.User
	require.NoError(t, db.Model(&models.User{}).Where("OrgID", "=", testOrgID).All(&users))
	require.Len(t, users, 2, "the organization must carry exactly one new member")

	var stored models.Organization
	require.NoError(t, db.Model(&models.Organization{}).Where("ID", "=", testOrgID).First(&stored))
	require.Equal(t, 2, stored.UserCount, "the stored user count must match the directory")
}

// TestReproTT4InvitationAcceptEnforcesUserLimit proves the accept path applies
// the same plan limit the invite path applies.
func TestReproTT4InvitationAcceptEnforcesUserLimit(t *testing.T) {
	t.Setenv("JWT_SECRET", "repro-signing-secret")

	org := &models.Organization{
		ID:        testOrgID,
		Slug:      "acme",
		Name:      "Acme",
		Plan:      models.PlanFree,
		Status:    "active",
		Limits:    models.PlanLimits{MaxUsers: 1},
		UserCount: 1,
	}
	owner := principalUser(testOrgID, "user#owner", models.RoleOwner, models.UserStatusActive)
	invitation := &models.Invitation{
		ID:        fmt.Sprintf("%s#invite#%s", testOrgID, "invite-limit"),
		OrgID:     testOrgID,
		InviteID:  "invite-limit",
		Email:     "invitee@example.test",
		Role:      models.RoleMember,
		InvitedBy: "user#owner",
		Token:     "limit-token",
		ExpiresAt: time.Now().Add(time.Hour).Unix(),
	}

	db := securityReproDB(t, org, owner, invitation)
	router := NewRouter(db)

	rec := serveRoute(router, httptest.NewRequest(
		http.MethodPost,
		"/invitations/accept",
		strings.NewReader(`{"token":"limit-token","password":"invitee-password"}`),
	))
	require.Equal(t, http.StatusForbidden, rec.Code,
		"accepting an invitation must not create a user past the plan limit")

	var users []models.User
	require.NoError(t, db.Model(&models.User{}).Where("OrgID", "=", testOrgID).All(&users))
	require.Len(t, users, 1, "a refused accept must not create a user")

	var kept []models.Invitation
	require.NoError(t, db.Model(&models.Invitation{}).All(&kept))
	require.Len(t, kept, 1, "a refused accept must not consume the invitation")
}

// TestReproTT5AdminCannotSuspendOwner is the owner-lockout control for TT-5.
func TestReproTT5AdminCannotSuspendOwner(t *testing.T) {
	owner := principalUser(testOrgID, "user#owner", models.RoleOwner, models.UserStatusActive)
	admin := principalUser(testOrgID, "user#admin", models.RoleAdmin, models.UserStatusActive)
	member := principalUser(testOrgID, "user#member", models.RoleMember, models.UserStatusActive)

	db := securityReproDB(t, testOrganization(), owner, admin, member)
	router := NewRouter(db)

	rec := serveRoute(router, securityReproRequest(
		http.MethodPut,
		"/organizations/org%23acme/users/user%23owner",
		"user#admin",
		"",
		`{"status":"suspended"}`,
	))
	require.Equal(t, http.StatusForbidden, rec.Code,
		"a plain admin must not be able to suspend the organization owner")

	var stored models.User
	require.NoError(t, db.Model(&models.User{}).Where("ID", "=", testOrgID+"#user#owner").First(&stored))
	require.Equal(t, models.UserStatusActive, stored.Status, "the owner must stay active")

	// A legitimate administrative action must still be allowed: an owner may
	// suspend a member, and an admin may suspend a member.
	memberRec := serveRoute(router, securityReproRequest(
		http.MethodPut,
		"/organizations/org%23acme/users/user%23member",
		"user#admin",
		"",
		`{"status":"suspended"}`,
	))
	require.Equal(t, http.StatusOK, memberRec.Code,
		"an admin must still be able to suspend an ordinary member")
}

// TestReproTT6RateLimitCountsAPIKeyUsage is the exhausted-limit control for
// TT-6: a key at its budget must be refused, and the budget must be the key's own
// count rather than a scan of nested usage metadata that never matched.
func TestReproTT6RateLimitCountsAPIKeyUsage(t *testing.T) {
	const keyID = "key#limited"

	org := &models.Organization{ID: testOrgID, Slug: "acme", Name: "Acme", Plan: models.PlanFree, Status: "active"}
	project := testProject("project#one", "One")
	key := &models.APIKey{
		ID:        testOrgID + "#" + keyID,
		OrgID:     testOrgID,
		KeyID:     keyID,
		Active:    true,
		RateLimit: 1,
	}
	// A historical usage row is a billing record, not the budget: the limiter
	// counts admitted requests in its own window.
	usage := &models.Resource{
		ID:           fmt.Sprintf("%s#resource#%s", testOrgID, "usage-1"),
		OrgID:        testOrgID,
		ResourceID:   "resource#usage-1",
		ProjectID:    "project#one",
		Timestamp:    time.Now(),
		Type:         models.ResourceTypeAPI,
		Name:         "api usage",
		Quantity:     1,
		Unit:         "requests",
		BillingCycle: time.Now().Format("2006-01"),
		APIKeyID:     keyID,
		Metadata:     map[string]string{"api_key_id": keyID},
	}

	db := securityReproDB(t, org, project, key, usage)
	handler := NewAPIKeyHandler(db)

	require.NoError(t, handler.CheckRateLimit(keyID),
		"the key's one allowed request must be admitted")
	require.Error(t, handler.CheckRateLimit(keyID),
		"a key that already used its one allowed request must be refused")
}

// TestReproTT6BandwidthUsageIsBounded proves bandwidth is a capped resource
// rather than an unbounded write.
func TestReproTT6BandwidthUsageIsBounded(t *testing.T) {
	const keyID = "key#bandwidth"

	org := &models.Organization{
		ID:     testOrgID,
		Slug:   "acme",
		Name:   "Acme",
		Plan:   models.PlanFree,
		Status: "active",
		Limits: getPlanLimits(models.PlanFree),
	}
	project := testProject("project#one", "One")
	key := &models.APIKey{
		ID:        testOrgID + "#" + keyID,
		OrgID:     testOrgID,
		KeyID:     keyID,
		Active:    true,
		RateLimit: 1000,
	}

	db := securityReproDB(t, org, project, key)
	router := NewRouter(db)

	const tebibyte = int64(1) << 40
	var accepted int
	for i := 0; i < 5; i++ {
		body := fmt.Sprintf(`{"project_id":"project#one","type":"bandwidth","quantity":%d}`, tebibyte)
		rec := serveRoute(router, securityReproRequest(
			http.MethodPost,
			"/organizations/org%23acme/resources",
			"",
			keyID,
			body,
		))
		if rec.Code == http.StatusOK {
			accepted++
		}
	}

	require.Less(t, accepted, 5,
		"recording five tebibytes of bandwidth must not succeed five times")
}

// TestReproTT6ReadsAreMetered proves reads are billable usage, not only
// explicitly recorded writes. Metering is applied here the way each entrypoint
// applies it — around the route table, after the caller's identity is known —
// because the route table itself no longer registers middleware. The
// end-to-end proof through the local entrypoint's own wiring is
// cmd/local's TestReproTT6LocalEntrypointMetersAuthenticatedReads.
func TestReproTT6ReadsAreMetered(t *testing.T) {
	const keyID = "key#metered"

	org := &models.Organization{ID: testOrgID, Slug: "acme", Name: "Acme", Plan: models.PlanFree, Status: "active"}
	key := &models.APIKey{
		ID:        testOrgID + "#" + keyID,
		OrgID:     testOrgID,
		KeyID:     keyID,
		Active:    true,
		RateLimit: 1000,
	}

	db := securityReproDB(t, org, key, testProject("project#one", "One"))
	router := MeterMiddleware(db)(NewRouter(db))

	rec := serveRoute(router, securityReproRequest(
		http.MethodGet,
		"/organizations/org%23acme/projects/project%23one",
		"",
		keyID,
		"",
	))
	require.Equal(t, http.StatusOK, rec.Code)

	stats := NewAPIKeyHandler(db).includeUsageStats(key)
	require.GreaterOrEqual(t, stats.TotalRequests, 1,
		"a served read must be metered for the API key that made it")
}
